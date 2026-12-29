const translate = @import("../../messages.zig").tr;
const shared = @import("../../i18n.zig").shared;
const std = @import("std");
const ui = @import("../controls.zig");
const Popup = @import("../popup.zig");
const Picker = @import("model.zig");
const rect = ui.rect;
const right = ui.right;
const bottom = ui.bottom;
const f = ui.f;

pub fn draw(self: *Picker, c: Popup.Canvas, b: ui.Rect) !void {
    const colors = c.colors();
    const x = b.x + 15;
    const end = right(b) - 15;
    const compact = b.width < 580;
    const remote = self.options.provider;
    const mode = self.options.mode;
    try c.dialogSurface(b, 4);
    const title_icon: ui.Icon = if (remote != null) .server else if (mode.saving()) .save else .folder_open;
    try c.icon(rect(x, b.y + 8, 22, 26), title_icon, 17, c.list.theme.iconColor(title_icon));
    try c.strong(rect(x + 30, b.y + 5, 190, 33), c.tr(self.options.title orelse mode.title()), 14.5, colors.ink);
    const host = if (remote) |r| r.label else translate(.local);
    if (b.width >= 365) try c.text(rect(x + 205, b.y + 6, b.width - 275, 30), .{ .value = host, .size = 12, .right = true, .color = if (remote != null) colors.aqua else colors.muted });
    try c.flatTool(rect(end - 20, b.y + 8, 25, 25), .close, .close, translate(.cancel), false);

    const nav = b.y + 43;
    try c.toolbarSurface(rect(b.x + 1, nav - 5, b.width - 2, 38), 0);
    try c.tool(rect(x - 2, nav, 28, 28), .up, .up, translate(.up_alt), false);
    try c.tool(rect(x + 28, nav, 27, 28), .refresh, .refresh, translate(.refresh_f5), false);
    var last = end;
    if (remote == null) {
        last -= 28;
        try c.tool(rect(last, nav, 28, 28), .new_folder, .plus, translate(.new_folder), self.creating);
    }
    last -= 29;
    try c.tool(rect(last, nav, 28, 28), .hidden, .eye, translate(.show_hidden_items_ctrl_h), self.hidden);
    const location = rect(x + 61, nav, last - x - 67, 28);
    try self.location.paint(c, location, .{ .focused = self.focus == .path, .invalid = self.validation.invalid == .path });
    _ = try c.hit(location, .path, translate(.go_to_path_ctrl_l));

    const filename = !mode.isFolder() or self.creating;
    const body = rect(x, b.y + 82, end - x, @max(8, b.height - (if (filename) @as(f32, 181) else 144)));
    try ui.Surface.frameStyle(c, body, c.style(.picker), 5);
    var list = body.inset(1);
    if (!compact) {
        const sidebar = rect(list.x, list.y, 153, list.height);
        try shortcuts(self, c.clipped(sidebar), sidebar);
        try c.vline(right(sidebar), sidebar.y, sidebar.height, colors.line);
        list.x += 154;
        list.width -= 154;
    }
    try rows(self, c.clipped(list), list);
    if (filename) {
        const y = bottom(body) + 9;
        try c.label(rect(x, y, 63, 28), if (self.creating) translate(.folder) else translate(.file_name), 12.3, colors.sub);
        const field = rect(x + 65, y, end - x - 65, 28);
        try self.nameField().paint(c, field, .{ .focused = self.focus == .name, .invalid = self.validation.invalid == .name });
        _ = try c.hit(field, .name, "");
    }
    const y = bottom(b) - 44;
    const hint = rect(x + 1, y, end - x - 192, 30);
    const selected = self.selectionCount();
    if (self.validation.invalid == null) {
        const text = if (self.reader.future != null)
            translate(.reading_folder)
        else if (self.creating)
            translate(.create_a_folder_here)
        else if (self.reader.page.truncated)
            translate(.partial_list_enter_a_path_to_go_directly)
        else if (mode.multi())
            (if (selected == 0) translate(.hold_ctrl_or_shift_to_select_several_folders) else try shared.count(c.scratch, selected, .label_1_folder_selected, .folders_selected))
        else if (self.options.hint) |tip|
            c.tr(tip)
        else
            try shared.count(c.scratch, self.visible.items.len, .one_item, .item_count);
        try c.label(hint, text, 11.8, colors.muted);
    }
    try Popup.button(c, rect(end - 178, y, 76, 30), .cancel, translate(.cancel), false, false, false);
    try Popup.button(c, rect(end - 94, y, 94, 30), .accept, if (self.creating) translate(.create) else c.tr(self.options.accept_label orelse mode.acceptLabel()), true, false, false);
}

fn shortcuts(self: *Picker, c: Popup.Canvas, box: ui.Rect) !void {
    const colors = c.colors();
    const remote = self.options.provider != null;
    try c.paintStyle(box, c.style(.hint), 4);
    var y = box.y + 4;
    var drives = false;
    var highlight = c.listHighlight(@src(), .{ .gap = 1 });
    for (self.roots, 0..) |path, i| {
        if (y > bottom(box)) break;
        const drive = !remote and path.len == 3 and path[1] == ':';
        if (i == 0 or (drive and !drives)) {
            try c.strong(rect(box.x + 12, y, box.width - 20, 24), if (remote) translate(.remote) else if (drive) translate(.this_pc) else translate(.workspace), 11.5, colors.muted);
            drives = drive;
            y += 24;
        }
        const row = rect(box.x + 5, y, box.width - 10, 26);
        const current = std.mem.eql(u8, path, self.folder());
        if (current) try c.rowSelection(row, 4);
        _ = try c.listItem(&highlight, row, .{ .root = i }, path);
        try c.icon(rect(row.x + 6, y, 19, 26), if (drive) .database else if (remote) .server else .folder, 14, c.list.theme.iconColor(if (drive) .database else if (remote) .server else .folder));
        const basename = std.fs.path.basename(path);
        try c.label(rect(row.x + 30, y, row.width - 35, 26), if (basename.len == 0) path else basename, 12.1, if (current) colors.ink else colors.sub);
        y += 27;
    }
    try highlight.paint();
}

fn rows(self: *Picker, c: Popup.Canvas, b: ui.Rect) !void {
    const colors = c.colors();
    const step = 27;
    const count = self.visible.items.len;
    self.rows = @max(1, ui.index((b.height - 4) / step));
    self.first = @min(self.first, count -| self.rows);
    if (self.reader.future != null or count == 0) {
        if (self.validation.invalid == null) try c.center(b, if (self.reader.future != null) translate(.reading_folder) else translate(.no_items_to_select), 12.5, colors.muted);
        return;
    }
    var highlight = c.listHighlight(@src(), .{ .gap = 1 });
    for (self.first..@min(self.first + self.rows, count)) |i| {
        const entry = self.row(i);
        const box = rect(b.x + 4, b.y + 3 + f(i - self.first) * step, b.width - 9, step - 1);
        if (entry.selected) try c.rowSelection(box, 4);
        const heat = try c.listItem(&highlight, box, .{ .entry = i }, entry.name);
        var x = box.x + 7;
        if (self.options.mode.multi()) {
            const cell = rect(x, box.y, 22, box.height);
            try c.checkbox(cell, .{ .toggle = i }, .{ .checked = entry.selected });
            x += 25;
        }
        const glyph = if (!entry.folder and self.options.file_icon != null) self.options.file_icon.?(c.list.theme, entry.name) else null;
        const icon: ui.Icon = if (entry.folder) .folder else if (glyph) |g| g.kind else .file;
        try c.icon(rect(x, box.y, 19, box.height), icon, 15, if (glyph) |g| g.color else c.list.theme.iconColor(icon));
        const ink = if (entry.selected) colors.ink else ui.mix(colors.sub, colors.ink, heat);
        try c.fittedTitle(rect(x + 26, box.y, right(box) - x - 62, box.height), entry.name, 12.6, .ui, ink);
        if (entry.folder) try c.icon(rect(right(box) - 28, box.y, 20, box.height), .right, 12, colors.muted);
    }
    try highlight.paint();
    if (count > self.rows) {
        const thumb = @max(16, b.height * f(self.rows) / f(count));
        try c.fill(rect(right(b) - 4, b.y + (b.height - thumb) * f(self.first) / f(count - self.rows), 3, thumb), c.scrollThumb(0, false), 2);
    }
}
