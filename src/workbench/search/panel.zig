//! Persistent counterpart to Search Everywhere. A result outlives the
//! palette, LSP reply, file index and tab order it came from.
const translate = @import("../../strings.zig").tr;
const sharedText = @import("zide_ui").i18n.shared.tr;
const std = @import("std");
const Toolbar = @import("../commands/toolbar.zig");
const Win = @import("win");
const api = Win.api;
const UI = @import("zide_ui");
const ui = @import("../interface.zig");
const App = @import("../app.zig");
const Workspace = @import("../../editor/workspace.zig");
const Icons = @import("../icons.zig");
const Search = @import("query.zig");
const Hit = @import("../../lsp/client.zig").Hit;
const Symbol = @import("../../editor/catalog.zig").Symbol;
const messages = @import("../../strings.zig").catalog;
const Allocator = std.mem.Allocator;
const rect = ui.rect;
const Panel = @This();

pub const Action = union(enum) {
    field,
    clear,
    refresh,
    scope: ui.Scope,
    result: usize,
    scroll,
};

const Source = struct {
    path: []const u8,
    uid: ?u64 = null,
    untitled: bool = false,
    symbol: ?Symbol = null,

    fn capture(a: Allocator, ws: *Workspace, open: bool, id: usize) !Source {
        if (!open) return .{ .path = try a.dupe(u8, ws.entries()[id].path) };
        const doc = &ws.tabs.items[id];
        return .{ .path = try a.dupe(u8, doc.path), .uid = doc.uid, .untitled = doc.untitled };
    }

    fn visit(self: Source, app: *App) !void {
        const ws = &app.layer.ws;
        const existing = if (self.uid) |id| ws.findUid(id) else null;
        if (existing == null and self.untitled) return app.tell(false, "该文档已关闭，请刷新搜索结果", .{});
        if (self.symbol) |sym| return app.jumpToSymbol(existing, self.path, sym);
        if (existing) |i| app.selectItem(.doc(i)) else try app.openFile(self.path);
    }
};

const Row = union(enum) {
    source: Source,
    semantic: Hit,
    profile: struct { index: usize, transport: []const u8, name: []const u8, host: []const u8 },
    command: ui.Command,

    fn capture(a: Allocator, app: *App, result: ui.Action, hits: []const Hit) !Row {
        const ws = &app.layer.ws;
        return switch (result) {
            .tab => |i| .{ .source = try .capture(a, ws, true, i) },
            .entry => |i| .{ .source = try .capture(a, ws, false, i) },
            .jump => |loc| blk: {
                var file = try Source.capture(a, ws, loc.open, loc.file);
                var symbol = Search.lookup(ws, loc) orelse return error.StaleSearchResult;
                symbol.name = try a.dupe(u8, symbol.name);
                file.symbol = symbol;
                break :blk .{ .source = file };
            },
            .language_hit => |i| blk: {
                var hit = hits[i];
                hit.path = try a.dupe(u8, hit.path);
                hit.name = try a.dupe(u8, hit.name);
                break :blk .{ .semantic = hit };
            },
            .remote_open => |i| blk: {
                const p = try app.remotes.profile(i);
                break :blk .{ .profile = .{ .index = i, .transport = p.transport(), .name = try a.dupe(u8, p.name), .host = try a.dupe(u8, p.host) } };
            },
            .command => |cmd| .{ .command = cmd },
            else => unreachable,
        };
    }

    fn same(self: Row, other: Row) bool {
        if (std.meta.activeTag(self) != std.meta.activeTag(other)) return false;
        return switch (self) {
            .source => |source| blk: {
                const rhs = other.source;
                if (!std.mem.eql(u8, source.path, rhs.path)) return false;
                const symbol = source.symbol orelse return rhs.symbol == null;
                const target = rhs.symbol orelse return false;
                break :blk symbol.row == target.row and std.mem.eql(u8, symbol.name, target.name);
            },
            .semantic => |hit| std.meta.eql(hit.position, other.semantic.position) and std.mem.eql(u8, hit.path, other.semantic.path) and std.mem.eql(u8, hit.name, other.semantic.name),
            .command => |cmd| cmd == other.command,
            .profile => |p| std.mem.eql(u8, p.transport, other.profile.transport) and std.mem.eql(u8, p.name, other.profile.name) and std.mem.eql(u8, p.host, other.profile.host),
        };
    }

    fn visit(self: Row, app: *App) anyerror!void {
        switch (self) {
            .source => |source| try source.visit(app),
            .semantic => |hit| try @import("../editor/language.zig").navigate(app, .{ .path = hit.path, .position = hit.position }),
            .command => |cmd| try app.command(cmd),
            .profile => |target| {
                if (app.remotes.profile(target.index)) |p| {
                    if (std.mem.eql(u8, target.transport, p.transport()) and std.mem.eql(u8, target.name, p.name) and std.mem.eql(u8, target.host, p.host)) return app.act(.{ .remote_open = target.index });
                } else |_| {}
                app.tell(false, "连接配置已更改，请刷新搜索结果", .{});
            },
        }
    }
};

box: UI.SearchBox = .{ .placeholder = "搜索…", .field = .{ .max_bytes = 4096 } },
scope: ui.Scope = .all,
focused: bool = false,
initialized: bool = false,
selected: usize = 0,
results: []const Row = &.{},
memory: std.heap.ArenaAllocator.State = .{},
needs_symbols: bool = false,
refresh_pending: bool = false,
reveal: bool = true,
field_bounds: ui.Rect = .{},
scroll: @import("../panel_scroll.zig") = .{},
row_height: f32 = 35,

pub fn deinit(self: *Panel, a: Allocator) void {
    self.box.deinit(a);
    self.memory.promote(a).deinit();
    self.* = .{};
}

fn replace(self: *Panel, app: *App, actions: []const ui.Action, hits: []const Hit, keep: bool) !void {
    var arena = std.heap.ArenaAllocator.init(app.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const rows = try a.alloc(Row, actions.len);
    for (rows, actions) |*row, action| row.* = try .capture(a, app, action, hits);
    var selected: usize = 0;
    if (keep and self.selected < self.results.len) {
        const current = self.results[self.selected];
        for (rows, 0..) |row, i| if (row.same(current)) {
            selected = i;
            break;
        };
    }
    self.memory.promote(app.allocator).deinit();
    self.memory = arena.state;
    self.results = rows;
    self.selected = selected;
    self.initialized = true;
    self.refresh_pending = false;
    self.reveal = !keep or self.focused;
    if (!keep) self.scroll.offset = 0;
}

pub fn capture(self: *Panel, app: *App) !void {
    const o = &app.overlay;
    std.debug.assert(o.mode == .search);
    try self.box.set(app.allocator, o.value());
    self.box.field.anchor = self.box.field.caret;
    self.scope = o.scope;
    try self.replace(app, o.results[0..o.count], o.language_hits, false);
    self.selected = o.selected;
    self.needs_symbols = !std.mem.eql(u8, o.language_query, o.value());
}

fn query(self: *Panel, app: *App, hits: []const Hit, keep: bool) !void {
    const ws = &app.layer.ws;
    for (ws.tabs.items) |*tab| try tab.index.update(tab);
    var actions: [Search.limit]ui.Action = undefined;
    const n = Search.collect(ws, self.scope, self.box.value(), &app.overlay.commands, &app.remotes, hits, &actions);
    try self.replace(app, actions[0..n], hits, keep);
}

fn restart(self: *Panel, app: *App) !void {
    try self.query(app, &.{}, false);
    self.needs_symbols = true;
    app.layer.language.search_len = 0;
}

/// File scans can finish after the palette has moved into the dock. Keep
/// server hits alive until their replacements have been copied.
pub fn update(self: *Panel, app: *App) !void {
    if (!self.initialized) return self.restart(app);
    if (!self.refresh_pending) return;
    var hits: [Search.limit]Hit = undefined;
    var n: usize = 0;
    for (self.results) |row| if (row == .semantic) {
        hits[n] = row.semantic;
        n += 1;
    };
    try self.query(app, hits[0..n], true);
}

pub fn symbols(self: *Panel, app: *App, hits: []const Hit) !void {
    try self.query(app, hits, self.selected != 0);
    self.needs_symbols = false;
}

pub fn typeText(self: *Panel, app: *App, text: []const u8) !void {
    if (try self.box.typeText(app.allocator, text)) try self.restart(app);
}

pub fn press(self: *Panel, action: Action, p: ui.Point, extend: bool) void {
    switch (action) {
        .field => {
            self.focused = true;
            self.box.place(self.field_bounds, p, extend);
        },
        .scroll => self.scroll.press(p),
        else => {},
    }
}

pub fn drag(self: *Panel, action: Action, p: ui.Point) void {
    switch (action) {
        .field => self.box.place(self.field_bounds, p, true),
        .scroll => self.scroll.drag(p),
        else => {},
    }
}

pub fn act(self: *Panel, app: *App, action: Action) anyerror!void {
    switch (action) {
        .scroll => return,
        .result => |i| {
            if (i >= self.results.len) return;
            self.selected = i;
            self.focused = false;
            self.reveal = true;
            return self.results[i].visit(app);
        },
        .field => self.focused = true,
        .refresh, .clear, .scope => {
            self.focused = true;
            if (action == .scope) self.scope = action.scope;
            if (action == .clear) _ = self.box.clear();
            try self.restart(app);
        },
    }
}

pub fn key(self: *Panel, app: *App, event: Win.KeyEvent) !bool {
    const code = event.virtual_key;
    const ctrl = event.modifiers.control;
    if (event.modifiers.alt) return false;
    if (ctrl) switch (code) {
        'A', 'C', 'X', 'V' => {},
        'F' => {
            self.box.field.selectAll();
            return true;
        },
        else => return false,
    };
    switch (code) {
        api.VK_ESCAPE => {
            self.focused = false;
            app.selectItem(.doc(app.layer.ws.active));
        },
        api.VK_TAB => try self.act(app, .{ .scope = Search.nextScope(self.scope, event.modifiers.shift) }),
        api.VK_RETURN => try self.act(app, .{ .result = self.selected }),
        api.VK_UP, api.VK_DOWN, api.VK_PRIOR, api.VK_NEXT => {
            const count = self.results.len;
            if (count == 0) return true;
            const page = @max(1, ui.index(self.scroll.view.height / self.row_height));
            self.selected = switch (code) {
                api.VK_UP => (self.selected + count - 1) % count,
                api.VK_DOWN => (self.selected + 1) % count,
                api.VK_PRIOR => self.selected -| page,
                else => @min(self.selected + page, count - 1),
            };
            self.reveal = true;
        },
        else => {
            try self.box.field.key(app.allocator, app.window, event);
            if (code == api.VK_BACK or code == api.VK_DELETE or (ctrl and (code == 'V' or code == 'X'))) try self.restart(app);
        },
    }
    return true;
}

const Label = struct {
    title: []const u8,
    detail: []const u8,
    icon: Icons.FileIcon,
    tip: []const u8,
};

fn label(c: ui.Canvas, ws: *const Workspace, commands: *const [Toolbar.commands.len]Toolbar.Item, row: Row) !Label {
    const theme = c.list.theme;
    switch (row) {
        .source => |src| {
            const path = ws.relative(src.path);
            if (src.symbol) |sym| return .{
                .title = sym.name,
                .detail = try c.format("{s}   ·   {d}", .{ path, sym.row + 1 }),
                .icon = Icons.symbol(theme, sym.kind),
                .tip = src.path,
            };
            return .{
                .title = std.fs.path.basename(src.path),
                .detail = std.fs.path.dirname(path) orelse if (src.untitled) translate(.open) else ws.folders.name,
                .icon = if (ws.findTab(src.path)) |i| Icons.document(theme, &ws.tabs.items[i]) else Icons.file(theme, src.path),
                .tip = src.path,
            };
        },
        .semantic => |hit| return .{
            .title = if (hit.name.len > 0) hit.name else std.fs.path.basename(hit.path),
            .detail = try c.format("{s}   ·   {d}:{d}", .{ ws.relative(hit.path), hit.position.line + 1, hit.position.character + 1 }),
            .icon = Icons.symbol(theme, hit.symbolKind()),
            .tip = hit.path,
        },
        .profile => |p| return .{
            .title = p.name,
            .detail = try c.format("{s}   ·   {s}", .{ p.transport, p.host }),
            .icon = .{ .kind = .server, .color = theme.iconColor(.server) },
            .tip = p.host,
        },
        .command => |cmd| {
            const item = commands[Toolbar.commandIndex(cmd).?];
            return .{
                .title = c.tr(item.name),
                .detail = if (item.shortcut.len == 0) translate(.actions) else item.shortcut,
                .icon = .{ .kind = item.icon, .color = item.iconColor(theme) },
                .tip = c.tr(item.name),
            };
        },
    }
}

pub fn paint(self: *Panel, c: ui.Canvas, b: ui.Rect, ws: *const Workspace, commands: *const [Toolbar.commands.len]Toolbar.Item, active: bool, show_info: bool) !void {
    if (b.width < 60 or b.height < 32) return;
    const colors = c.colors();
    const wide = b.width >= 535;
    const header = rect(b.x + 8, b.y + 6, b.width - 16, 28);
    const scope_width: f32 = if (wide) @min(322, header.width * 0.46) else 0;
    const info_width: f32 = if (b.width >= 170) 29 else 0;
    const field = rect(header.x, header.y, @max(20, header.width - scope_width - info_width - (if (wide) @as(f32, 43) else 34)), 28);
    if (c.interactive) self.field_bounds = field;
    var state = try c.state(field, .{ .search_item = .field }, "");
    state.focused = active and self.focused;
    try self.box.paint(c, field, state);
    if (!self.box.clearBounds(field).empty()) _ = try c.hit(self.box.clearBounds(field), .{ .search_item = .clear }, translate(.clear_search));
    if (info_width > 0) try @import("../panel_info.zig").button(c, rect(ui.right(header) - 56, header.y, 27, 28), .search, show_info, null);
    try c.flatTool(rect(ui.right(header) - 27, header.y, 27, 28), .{ .search_item = .refresh }, .refresh, translate(.refresh_search_results), false);
    const track = if (wide) rect(ui.right(field) + 8, header.y, scope_width, 28) else rect(header.x, ui.bottom(header) + 6, header.width, 26);
    if (b.height >= 96 or wide) try Search.scopes(c, track, self.scope, true);
    const top = if (b.height < 96) ui.bottom(header) + 4 else ui.bottom(track) + 6;
    const footer: f32 = if (show_info and b.height >= 162 and info_width > 0) 23 else 0;
    const view = rect(b.x + 4, top, b.width - 8, @max(0, ui.bottom(b) - top - footer));
    if (view.empty()) return;
    if (footer > 0) {
        const footer_box = rect(header.x + 3, ui.bottom(view), header.width - 6, footer);
        try c.hline(header.x, footer_box.y, header.width, ui.alpha(colors.ink, 0.075));
        const count = if (ws.files.indexing()) translate(.indexing) else try c.formatText(messages.message(.found), .{self.results.len});
        try c.label(footer_box, count, 11.3, colors.sub);
        if (self.results.len != 0 and footer_box.width > 162) try c.text(footer_box, .{
            .value = try c.format("{d} / {d}", .{ self.selected + 1, self.results.len }),
            .right = true,
            .size = 11.3,
            .color = colors.muted,
        });
    }
    const area = c.clipped(view);
    // A normal side dock still has room for the name and a shortened path.
    // Keep the header breakpoint independent of the result row breakpoint.
    const single = view.width >= 246;
    const height: f32 = if (single) 26 else 35;
    if (c.interactive) {
        self.row_height = height;
        if (self.reveal) {
            const y = height * ui.f(self.selected);
            self.scroll.offset = @max(0, @min(y, @max(self.scroll.offset, y + height - view.height)));
            self.reveal = false;
        }
    }
    const total = height * ui.f(self.results.len);
    const origin = try self.scroll.begin(area, .{ .search_item = .scroll }, view, total);
    if (self.results.len == 0) return area.center(view, sharedText(.no_matches), 12.5, colors.sub);
    const first = ui.index((view.y - origin) / height);
    const end = @min(self.results.len, first + ui.index(view.height / height) + 2);
    var hover = area.listHighlight(@src(), .{ .radius = 5, .gap = 1 });
    for (first..end) |i| {
        const row = rect(view.x, origin + ui.f(i) * height, view.width - (if (total > view.height) @as(f32, 11) else 0), height - 1);
        const info = try label(c, ws, commands, self.results[i]);
        const heat = try area.listItem(&hover, row, .{ .search_item = .{ .result = i } }, info.tip);
        if (self.selected == i) try area.rowSelection(row, 5);
        try area.icon(rect(row.x + 5, row.y, 22, row.height), info.icon.kind, 15, info.icon.color);
        const content = rect(row.x + 32, row.y, @max(0, row.width - 41), row.height);
        const title_width = if (single) @min(310, content.width * if (wide) @as(f32, 0.45) else 0.56) else content.width;
        const title = rect(content.x, content.y, title_width, if (single) row.height else 19);
        const detail = if (single) rect(ui.right(title) + 12, content.y, content.width - title_width - 12, row.height) else rect(content.x, content.y + 17, content.width, 16);
        try area.fittedTitle(title, info.title, 12.2, .strong, colors.ink);
        try area.fittedTitle(detail, info.detail, 11.1, .ui, if (self.selected == i or heat > 0) colors.sub else colors.muted);
    }
    try hover.paint();
}
