//! A single scrollable, searchable table surface for non-section views.
//! The query and row selection belong to the workbench. The byte model
//! remains unaware of fonts, widgets and window focus.
const translate = @import("../../strings.zig").tr;
const std = @import("std");
const ui = @import("../interface.zig");
const UI = @import("zide_ui");
const Win = @import("win");
const Binary = @import("../../editor/binary/model.zig");
const Links = Binary.Links;
const Role = Links.Symbol.Role;
const panel = @import("panel.zig");
const ranges = @import("ranges.zig");
const Kind = @import("../visualization/modes.zig").Kind;
const Group = UI.ToggleGroup(ui.Action);
const Tables = @This();
const a = panel.action;
const rect = ui.rect;
const f = ui.f;
const right = ui.right;
const bottom = ui.bottom;

uid: ?u64 = null,
revision: ?u64 = null,
kind: ?Kind = null,
selected: ?usize = null,
box: UI.SearchBox = .{ .placeholder = "搜索符号或库名", .field = .{ .max_bytes = 512 } },
field: ui.Rect = .{},
focused: bool = false,
scope: ?Role = null,
library: ?usize = null,
dirty: bool = true,
matches: std.ArrayList(u32) = .empty,

pub fn deinit(self: *Tables, alloc: std.mem.Allocator) void {
    self.box.deinit(alloc);
    self.matches.deinit(alloc);
    self.* = .{};
}

pub fn enter(self: *Tables, id: u64, model: *Binary, kind: Kind) void {
    const switched = self.uid != id;
    if (switched) {
        self.reset();
        self.uid = id;
    }
    if (self.revision != model.revision) {
        self.revision = model.revision;
        self.dirty = true;
        self.library = null;
        self.selected = null;
    }
    if (!switched and self.kind == kind) return;
    self.kind = kind;
    self.focused = false;
    self.selected = null;
    model.graph_count = null;
    model.graph = .{};
}

fn reset(self: *Tables) void {
    self.scope = null;
    self.library = null;
    _ = self.box.clear();
    self.dirty = true;
}

pub fn captures(self: *const Tables, app: anytype) bool {
    return self.focused and self.kind == .symbols and self.uid == app.layer.ws.doc().uid and
        app.layer.frame.dock.isActive(.graph) and app.owns(.graph);
}

pub fn typeText(self: *Tables, alloc: std.mem.Allocator, text: []const u8) !void {
    if (try self.box.typeText(alloc, text)) self.dirty = true;
}

pub fn key(self: *Tables, app: anytype, event: Win.KeyEvent) !bool {
    const k = event.virtual_key;
    if (event.modifiers.alt) return false;
    if (event.modifiers.control) switch (k) {
        'A', 'X', 'V', 'C' => {},
        'F' => {
            self.box.field.selectAll();
            return true;
        },
        'G' => {
            self.focused = false;
            return false;
        },
        else => return false,
    };
    switch (k) {
        Win.api.VK_ESCAPE => {
            if (self.box.clear()) self.dirty = true else self.focused = false;
        },
        Win.api.VK_RETURN => {
            self.focused = false;
            const doc = app.layer.ws.doc();
            if (doc.binary) |*bin| {
                try self.filter(app.allocator, bin);
                if (self.matches.items.len != 0) try app.act(a(.{ .symbol = self.matches.items[0] }));
            }
        },
        else => {
            try self.box.field.key(app.allocator, app.window, event);
            if (k == Win.api.VK_BACK or k == Win.api.VK_DELETE or (event.modifiers.control and (k == 'V' or k == 'X'))) self.dirty = true;
        },
    }
    return true;
}

pub fn activate(self: *Tables, app: anytype, op: panel.Action) void {
    const doc = app.layer.ws.doc();
    if (self.uid != doc.uid) return;
    switch (op) {
        .query => {
            self.focused = true;
            self.box.place(self.field, app.controls.pointer, false);
        },
        .clear_query => {
            self.focused = true;
            _ = self.box.clear();
            self.dirty = true;
        },
        .scope => |value| {
            self.scope = value;
            self.dirty = true;
        },
        .all_symbols => self.reset(),
        .members => |id| {
            self.reset();
            self.library = id;
            _ = app.layer.visuals.modes.choose(doc.uid, .symbols);
            app.desk.invalidate();
        },
        .library, .symbol, .directory, .program => |id| self.selected = id,
        else => {},
    }
}

// The panel reuses its filtered list across files and outlives any one model.
fn filter(self: *Tables, owner: std.mem.Allocator, bin: *Binary) !void {
    if (!self.dirty) return;
    const links = try bin.linkage();
    self.matches.clearRetainingCapacity();
    const q = std.mem.trim(u8, self.box.value(), " \t");
    for (links.symbols.items, 0..) |*s, i| {
        if (self.library) |lib| if (s.library != lib) continue;
        if (self.scope) |role| if (s.role != role) continue;
        if (q.len != 0 and std.ascii.findIgnoreCase(s.name, q) == null and
            std.ascii.findIgnoreCase(links.owner(s), q) == null and std.ascii.findIgnoreCase(s.extra, q) == null) continue;
        try self.matches.append(owner, @intCast(i));
    }
    bin.graph.first = 0;
    self.selected = null;
    self.dirty = false;
}

fn queryBar(self: *Tables, c: ui.Canvas, box: ui.Rect, links: *const Links) !void {
    const group_w: f32 = if (box.width < 250) 0 else if (box.width < 552) 132 else 288;
    const field = rect(box.x + 6, box.y + 4, @max(18, box.width - group_w - 17), 25);
    if (c.interactive) self.field = field;
    var state = try c.state(field, a(.query), "");
    state.focused = self.focused;
    try self.box.paint(c, field, state);
    const clear = self.box.clearBounds(field);
    if (!clear.empty()) _ = try c.hit(clear, a(.clear_query), translate(.clear_search));
    if (self.library) |lib| if (lib < links.libraries.items.len) {
        const p = c.colors();
        const r = rect(field.x, bottom(field) + 4, box.width - 12, 22);
        const hit = try c.hit(r, a(.all_symbols), translate(.show_all_symbols));
        try c.fill(r, ui.alpha(p.sky, 0.10 + 0.06 * hit), 5);
        try c.icon(rect(r.x + 4, r.y, 22, 22), .funnel, 13, p.sky);
        try c.fittedTitle(rect(r.x + 28, r.y, r.width - 55, 22), links.libraries.items[lib].name, 11.5, .code, p.sub);
        try c.icon(rect(right(r) - 26, r.y, 22, 22), .close, 13, p.sub);
    };
    if (group_w == 0) return;
    const roles = [_]?Role{ null, .imported, .exported, .global, .local };
    const labels = [_][]const u8{ "全部", "导入", "导出", "全局", "局部" };
    var items: [roles.len]Group.Item = undefined;
    var chosen: usize = 0;
    for (roles, 0..) |role, i| {
        if (role == self.scope) chosen = i;
        items[i] = .{ .action = a(.{ .scope = role }), .tip = c.tr(labels[i]) };
        if (group_w < 150) items[i].icon = symbolIcon(role) else items[i].label = c.tr(labels[i]);
    }
    try Group.paintSingle(c, rect(right(box) - group_w - 6, field.y, group_w, field.height), &items, chosen);
}

pub fn paint(self: *Tables, owner: std.mem.Allocator, id: u64, model: *Binary, c: ui.Canvas, b: ui.Rect, kind: Kind, show_info: bool) !void {
    if (b.empty()) return;
    if (!c.interactive and (self.uid != id or self.kind != kind or self.revision != model.revision)) return;
    var preview = model.*;
    const bin = if (c.interactive) model else &preview;
    const table = kind == .symbols or kind == .libraries;
    if (!c.interactive and table and !bin.links.valid) return;
    if (table) _ = try bin.linkage();
    const p = c.colors();
    const info = &bin.info;
    const links = &bin.links;
    const programs = kind == .segments;
    const entries = if (programs) info.programs.items else info.directories.items;
    var y = b.y;
    if (kind == .symbols) {
        if (!c.interactive and self.dirty) return;
        try self.filter(owner, bin);
        const h: f32 = if (self.library != null) 58 else 33;
        try self.queryBar(c, rect(b.x, y, b.width, h), links);
        y += h;
    }
    const count = switch (kind) {
        .libraries => links.libraries.items.len,
        .symbols => self.matches.items.len,
        else => entries.len,
    };
    bin.graph_count = count;
    const head = rect(b.x, y, b.width, 25);
    try c.fill(head, ui.alpha(p.ink, 0.045), 0);
    const count_text = if (kind == .symbols and count != links.symbols.items.len)
        try c.format("{s}   {d} / {d}", .{ kind.title(), count, links.symbols.items.len })
    else
        try c.format("{s}   {d}", .{ kind.title(), count });
    const warning = if (info.limited or (table and links.limited)) translate(.display_limit_reached) else if (info.malformed or (table and links.malformed)) translate(.incomplete_table) else "";
    const label = if (warning.len != 0) try c.format("{s}    ·    {s}", .{ count_text, warning }) else count_text;
    const columns = Columns.layout(rect(b.x + 3, y, b.width - 14, 25), kind);
    const headings = columns.wide and warning.len == 0;
    const label_end = if (headings) columns.detail_x - 8 else right(head) - 10;
    try c.fittedTitle(rect(head.x + 10, y, label_end - head.x - 10, 25), label, 11.5, .ui, if (warning.len > 0) p.gold else p.sub);
    if (headings) try columns.paintHeader(c, head, info, kind);
    if (warning.len != 0) _ = try c.hit(head, .block, label);
    y = bottom(head);
    const rest = bottom(b) - y;
    if (rest <= 0) return;
    const details: f32 = if (!show_info or count == 0 or rest < 160) 0 else if (!table and b.width < 425) 100 else 82;
    const list = rect(b.x, y, b.width, rest - details);
    const height: f32 = if (columns.wide) 29 else 46;
    const state = panel.begin(bin, .graph, list, height);
    if (count == 0) {
        const msg = switch (kind) {
            .libraries => "未找到动态依赖",
            .symbols => "没有匹配的符号",
            .directories => "没有数据目录",
            else => "没有程序头",
        };
        try c.center(list, c.tr(msg), 12, p.muted);
        return;
    }
    const content = c.clipped(list);
    var active = self.selected orelse if (kind == .symbols) @as(usize, self.matches.items[0]) else 0;
    var highlight = content.listHighlight(@src(), .{ .radius = 4 });
    for (state.first..@min(count, state.first + state.visible + 1)) |i| {
        const index = if (kind == .symbols) self.matches.items[i] else i;
        const r = rect(b.x + 3, y + height * f(i - state.first), list.width - 14, height);
        const hit: panel.Action = switch (kind) {
            .symbols => .{ .symbol = index },
            .libraries => .{ .library = index },
            .segments => .{ .program = index },
            else => .{ .directory = index },
        };
        if (c.interactive and r.contains(c.controls.pointer)) active = index;
        if (self.selected == index) try content.rowSelection(r.inset(1), 4);
        const data = try row(content, bin, kind, index);
        _ = try content.listItem(&highlight, r, a(hit), data.name);
        try data.paint(content, r, columns, kind, index);
    }
    try highlight.paint();
    try panel.scrollbar(bin, .graph, content);
    if (details == 0) return;
    const foot = rect(b.x, bottom(b) - details, b.width, details);
    if (table) {
        try linkDetails(c, foot, bin, kind, active);
    } else if (active < entries.len) try ranges.detail(c, foot, info, &entries[active], if (programs) .program else .directory);
}

/// Reserve the same column boundaries for the header and every row.
const Columns = struct {
    wide: bool,
    detail_x: f32,
    value_x: f32,
    value_width: f32,

    fn layout(r: ui.Rect, kind: Kind) Columns {
        const wide = r.width >= 600;
        const value: f32 = if (!wide) @max(0, @min(134, r.width * 0.41)) else if (kind == .symbols) 145 else 104;
        const value_x = right(r) - value - 4;
        const detail = if (wide) std.math.clamp(r.width * 0.38, 224, 420) else 0;
        return .{ .wide = wide, .detail_x = value_x - detail, .value_x = value_x, .value_width = value };
    }

    fn paintHeader(self: Columns, c: ui.Canvas, r: ui.Rect, info: *const Binary.Info, kind: Kind) !void {
        const color = c.colors().muted;
        const detail = switch (kind) {
            .libraries => translate(.type_and_file_offset),
            .symbols => translate(.type_and_source),
            .segments => try c.format("{s}    VA    {s}", .{ translate(.permissions), translate(.memory_size) }),
            else => try c.format("RVA    {s}", .{translate(.file_size)}),
        };
        const value = switch (kind) {
            .libraries => translate(.imported_symbols),
            .symbols => if (info.format == .archive) translate(.file_offset) else if (info.kind == .object) translate(.section_offset) else if (info.image_base != null) (if (info.symbol_count == 0) "RVA" else translate(.address)) else "VA",
            else => translate(.file_offset),
        };
        try c.fittedTitle(rect(self.detail_x, r.y, self.value_x - self.detail_x - 8, r.height), detail, 11, .ui, color);
        const v = rect(self.value_x, r.y, self.value_width, r.height);
        if (kind == .libraries) try c.center(v, value, 11, color) else try c.text(v, .{ .value = value, .right = true, .size = 11, .color = color });
    }
};

const Row = struct {
    name: []const u8,
    detail: []const u8,
    value: []const u8,
    icon: ui.Icon,
    color: ui.Color,
    members: bool = false,

    fn paint(self: Row, c: ui.Canvas, r: ui.Rect, columns: Columns, kind: Kind, i: usize) !void {
        const p = c.colors();
        const wide = columns.wide;
        const col = columns.value_width;
        const end = columns.value_x;
        const title_end = columns.detail_x;
        const x = r.x + 29;
        const h: f32 = if (wide) r.height else 24;
        try c.icon(rect(r.x + 5, r.y, 18, h), self.icon, 14, self.color);
        try c.fittedTitle(rect(x, r.y, title_end - x - 4, h), self.name, 12, .code, p.ink);
        if (wide) {
            try c.fittedTitle(rect(title_end, r.y, end - title_end - 8, h), self.detail, 11, .code, p.muted);
        } else {
            try c.fittedTitle(rect(x, r.y + 21, r.width - 32, 20), self.detail, 11, .code, p.muted);
        }
        const value = rect(end, r.y + (h - 21) / 2, col, 21);
        if (kind == .libraries and self.members) {
            const heat = try c.hit(value, a(.{ .members = i }), translate(.show_imported_symbols));
            try c.fill(value, ui.alpha(p.sky, 0.09 + 0.09 * heat), 5);
            try c.icon(rect(right(value) - 22, value.y, 19, 21), .right, 12, p.sky);
            try c.center(rect(value.x, value.y, col - 16, 21), self.value, 11.5, p.sky);
        } else {
            const width = @min(col, c.font(.code, 11).width(self.value) + 4);
            try c.fittedTitle(rect(right(value) - width, value.y, width, 21), self.value, 11, .code, p.sub);
        }
    }
};

fn symbolName(c: ui.Canvas, bin: *const Binary, sym: *const Links.Symbol) ![]const u8 {
    if (sym.name.len > 0) return sym.name;
    if (sym.ordinal != Links.none) return c.format("#{d}", .{sym.ordinal});
    if (bin.info.sectionById(sym.section)) |s| return s.name();
    return translate(.unnamed);
}

fn symbolIcon(role: ?Role) ui.Icon {
    return switch (role orelse return .symbol_table) {
        .imported => .import_symbol,
        .exported => .export_symbol,
        .global => .global_symbol,
        .local => .local_symbol,
    };
}

fn row(c: ui.Canvas, bin: *const Binary, kind: Kind, index: usize) !Row {
    const p = c.colors();
    const links = &bin.links;
    if (kind == .libraries) {
        const lib = links.libraries.items[index];
        const detail = try c.format("{s}   ·   0x{X}", .{ lib.kind.label(), lib.target });
        return .{ .name = lib.name, .detail = detail, .value = if (lib.count > 0) try c.format("{d}", .{lib.count}) else "", .icon = switch (lib.kind) {
            .interpreter => .executable_file,
            .runpath, .rpath => .folder,
            else => .library,
        }, .color = p.aqua, .members = lib.count != 0 };
    }
    if (kind == .symbols) {
        const sym = &links.symbols.items[index];
        const owner = links.owner(sym);
        const label = try symbolName(c, bin, sym);
        const section = if (bin.info.sectionById(sym.section)) |s| s.name() else "";
        const tail = if (owner.len > 0) owner else if (sym.extra.len > 0) sym.extra else section;
        const detail = if (sym.table == .regular or sym.table == .dynamic)
            try c.format("{s}   {s}  {s}   {s}", .{ sym.table.label(), sym.typeLabel(), sym.bindLabel(), tail })
        else
            try c.format("{s}   {s}", .{ sym.typeLabel(), tail });
        return .{
            .name = label,
            .detail = detail,
            .value = if ((sym.role == .imported or sym.section == 0) and sym.address == 0) "UND" else if (sym.table == .archive) try c.format("0x{X}", .{sym.target}) else try c.format("0x{X}", .{sym.address}),
            .icon = symbolIcon(sym.role),
            .color = switch (sym.role) {
                .imported => p.sky,
                .exported => p.aqua,
                .global => p.gold,
                .local => p.lilac,
            },
        };
    }
    const s = if (kind == .segments) &bin.info.programs.items[index] else &bin.info.directories.items[index];
    const location = try ranges.location(c, &bin.info, s);
    const perm = if (kind == .segments) try ranges.perms(c, s) else "";
    return .{ .name = try c.format("#{d}  {s}", .{ s.index, s.name() }), .detail = try c.format("{s}   {s}   {d} B", .{ perm, location, s.virtual_size }), .value = if (s.size == 0) "—" else try c.format("0x{X}", .{s.offset}), .icon = if (s.executable) .instructions else kind.icon(), .color = if (s.executable) p.sky else if (s.writable) p.gold else p.aqua };
}

fn linkDetails(c: ui.Canvas, foot: ui.Rect, bin: *const Binary, kind: Kind, index: usize) !void {
    const p = c.colors();
    const links = &bin.links;
    var label: []const u8 = "";
    var meta: []const u8 = "";
    var source: []const u8 = "";
    var destination: usize = 0;
    var record: usize = 0;
    var code: ?usize = null;
    if (kind == .libraries) {
        if (index >= links.libraries.items.len) return;
        const lib = links.libraries.items[index];
        label = lib.name;
        meta = lib.kind.label();
        record = lib.record;
        destination = lib.target;
        if (lib.address) |rva| source = try c.format("IAT  0x{X}    {s}  {d}", .{ rva, translate(.imported_symbols), lib.count });
    } else {
        if (index >= links.symbols.items.len) return;
        const s = &links.symbols.items[index];
        label = try symbolName(c, bin, s);
        meta = if (s.ordinal != Links.none) try c.format("{s}   #{d}   RVA 0x{X}", .{ s.typeLabel(), s.ordinal, s.address }) else try c.format("{s}   {s}   {s}   0x{X}   {d} B", .{ s.table.label(), s.bindLabel(), s.typeLabel(), s.address, s.size });
        const owner = links.owner(s);
        const sec = if (bin.info.sectionById(s.section)) |sec| sec.name() else if (s.location(&bin.info)) |off| (if (bin.info.sectionAt(off)) |si| bin.info.sections.items[si].name() else "") else "";
        code = s.codeOffset(&bin.info);
        source = try c.format("{s}   {s}   {s}", .{ if (owner.len != 0) owner else sec, s.extra, if (s.section == 0) "UND" else "" });
        record = s.record;
        destination = s.destination(&bin.info);
    }
    try c.fill(foot, ui.alpha(p.sub, 0.047), 0);
    try c.hline(foot.x, foot.y, foot.width, p.line);
    const lines = [_][]const u8{ label, meta, source, try c.format("{s}  0x{X}    ·    {s}  0x{X}", .{ translate(.file_offset), destination, translate(.table_entry), record }) };
    for (lines, 0..) |text, i| {
        const line = rect(foot.x + 10, foot.y + 3 + f(i) * 19, foot.width - if (i == 0) (if (code != null) @as(f32, 80) else 52) else 20, 19);
        try c.fittedTitle(line, text, if (i == 0) 12 else 11, .code, if (i == 0) p.ink else if (i == 1) p.sub else p.muted);
        _ = try c.hit(line, .block, text);
    }
    if (code) |at| try c.flatTool(rect(right(foot) - 63, foot.y + 2, 26, 22), a(.{ .code = at }), .instructions, translate(.open_file_disassembly), false);
    try c.flatTool(rect(right(foot) - 35, foot.y + 2, 26, 22), a(.{ .record = record }), .crosshair, translate(.go_to_table_record), false);
}
