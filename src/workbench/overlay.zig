const translate = @import("../strings.zig").tr;
const sharedText = @import("zide_ui").i18n.shared.tr;
const messages = @import("../strings.zig").catalog;
const std = @import("std");
const ui = @import("interface.zig");
const Chrome = @import("chrome.zig");
const Icons = @import("icons.zig");
const Frame = @import("layout/frame.zig");
const View = @import("editor/view.zig");
const HoverCard = @import("editor/hover_card.zig");
const Workspace = @import("../editor/workspace.zig");
const columns = @import("zide_ui").columns;
const Canvas = ui.Canvas;
const Action = ui.Action;
const rect = ui.rect;
const right = ui.right;
const bottom = ui.bottom;
const f = ui.f;
const rgb = ui.rgb;
const alpha = ui.alpha;
const Overlay = @This();

const Search = @import("search/query.zig");
pub const Mode = enum { none, search, main, file, edit, view, build, more, panel, layout, dock, tabs, quick, commands, find, go_to, rename_view, rename_symbol, rename_wait, notifications, context, remote_input, completion, language_info, references, format_input, target_pick, variant_pick, link_pick, build_pick };
pub const Prompt = enum {
    quick,
    add,
    proxy,
    forward,
    search,
    mkdir,
    rename,
    pub fn title(self: Prompt) []const u8 {
        return switch (self) {
            .quick => translate(.quick_connect_via_ssh),
            .add => translate(.save_ssh_connection),
            .proxy => translate(.add_proxy_name_protocol_address_optional_cred_for),
            .forward => translate(.forward_a_port_on_this_layer_l_local),
            .search => translate(.search_remote_file_contents),
            .mkdir => translate(.new_remote_folder),
            .rename => translate(.rename_selected_remote_file),
        };
    }
    pub fn hint(self: Prompt) []const u8 {
        return switch (self) {
            .quick, .add => translate(.user_host_22_project_or_ssh_alias),
            .proxy => translate(.office_socks5_127_0_0_1_1080_or),
            .forward => translate(.l_8080_localhost_80_or_r_9000_localhost),
            .rename => translate(.relative_file_hint),
            .mkdir => translate(.relative_folder_hint),
            .search => translate(.enter_case_sensitive_search_text),
        };
    }
};
const Toolbar = @import("commands/toolbar.zig");
pub const Item = Toolbar.Item;
const Keymap = @import("commands/keymap.zig");
const max_results = Search.limit;
mode: Mode = .none,
toolbar: ui.ToolbarMenu = .{},
commands: [Toolbar.commands.len]Item = Toolbar.commands,
shortcut_text: [Keymap.entries.len]Keymap.Chord.Buffer = undefined,
overrides: [Keymap.entries.len]ui.ToolbarMenu.Shortcut = undefined,
notifications: @import("zide_ui").components.Notifications = .{},
scope: ui.Scope = .all,
origin: ui.Point = ui.none,
opened: f32 = 0,
query: [4096]u8 = undefined,
registry: ?*const @import("../remote/registry.zig") = null,
prompt: Prompt = .quick,
format_prompt: @import("preferences/format_panel.zig").Prompt = .{},
rename_from: [4096]u8 = undefined,
rename_len: usize = 0,
rename_ticket: u64 = 0,
choices: []const @import("../lsp/protocol.zig").Completion = &.{},
info: @import("../editor/inspection.zig") = .{},
language_hits: []const @import("../lsp/client.zig").Hit = &.{},
related: bool = false,
language_query: []const u8 = "",
len: usize = 0,
select_all: bool = false,
selected: usize = 0,
first: usize = 0,
results: [max_results]Action = undefined,
count: usize = 0,
owner: ?ui.Dock.Id = null,
target: ui.Dock.Id = ui.Dock.invalid,
pin_target: ?ui.Dock.Item = null,
// The asynchronous file index may be replaced while a menu is open.
browser_path: std.ArrayList(u8) = .empty,
bounds: ui.Rect = .{},
matches: usize = 0,

/// Called only on preference changes. The menu and palette borrow labels
/// from this overlay rather than from frame scratch memory.
pub fn refreshShortcuts(self: *Overlay, keys: *const Keymap) void {
    var count: usize = 0;
    for (keys.values, Keymap.entries, &self.shortcut_text) |binding, entry, *buf| {
        if (binding.eql(entry.default)) continue;
        self.overrides[count] = .{ .cmd = entry.item.cmd, .label = binding.caption(buf) };
        count += 1;
    }
    self.toolbar.shortcuts = self.overrides[0..count];
    for (&self.commands, Toolbar.commands) |*out, original| out.shortcut = self.toolbar.shortcut(original);
}

pub fn targetMenu(self: *const Overlay) bool {
    return switch (self.mode) {
        .target_pick, .variant_pick, .link_pick, .build_pick => true,
        else => false,
    };
}
pub fn input(self: *const Overlay) bool {
    if (self.mode == .rename_symbol) return true;
    return self.mode == .references or self.mode == .remote_input or self.mode == .format_input or self.mode == .search or self.mode == .tabs or self.mode == .quick or self.mode == .commands or self.mode == .go_to or self.mode == .rename_view or self.mode == .find;
}
pub fn value(self: *const Overlay) []const u8 {
    return self.query[0..self.len];
}
pub fn show(self: *Overlay, mode: Mode, origin: ui.Point, time: f32, ws: *Workspace) void {
    self.mode = mode;
    self.pin_target = null;
    self.browser_path.clearRetainingCapacity();
    Toolbar.show(&self.toolbar, mode);
    if (mode == .notifications) self.notifications.first = 0;
    self.scope = .all;
    self.origin = origin;
    self.opened = time;
    self.len = 0;
    self.select_all = false;
    self.bounds = .{};
    if (mode == .find) {
        const selection = ws.doc().selection();
        if (selection.len < self.query.len and std.mem.findScalar(u8, selection, '\n') == null) {
            @memcpy(self.query[0..selection.len], selection);
            self.len = selection.len;
            self.select_all = self.len > 0;
        }
    }
    self.filter(ws);
}
pub fn close(self: *Overlay) void {
    self.rename_ticket = 0;
    self.mode = .none;
    self.toolbar.close();
    self.choices = &.{};
    self.info.clear();
    self.language_hits = &.{};
    self.related = false;
    self.language_query = "";
    self.rename_len = 0;
    self.len = 0;
    self.bounds = .{};
    self.count = 0;
}
pub fn append(self: *Overlay, ws: *Workspace, s: []const u8) void {
    if (self.select_all) self.len = 0;
    self.select_all = false;
    var it = std.unicode.Utf8View.initUnchecked(s).iterator();
    while (it.nextCodepointSlice()) |cp| {
        if (cp[0] < 32 or cp.len + self.len > self.query.len) break;
        if (self.mode == .go_to and !std.ascii.isDigit(cp[0])) continue;
        if (self.mode == .rename_view and self.len + cp.len > 72) break;
        @memcpy(self.query[self.len..][0..cp.len], cp);
        self.len += cp.len;
    }
    self.filter(ws);
}
pub fn backspace(self: *Overlay, ws: *Workspace) void {
    self.len = if (self.select_all) 0 else columns.prev(self.value(), self.len);
    self.select_all = false;
    self.filter(ws);
}
pub fn navigate(self: *Overlay, reverse: bool) void {
    if (self.mode == .notifications) return self.notifications.scroll(reverse);
    if (self.count == 0) return;
    self.selected = if (reverse) (self.selected + self.count - 1) % self.count else (self.selected + 1) % self.count;
}
pub fn current(self: *const Overlay) ?Action {
    if (self.selected >= self.count) return null;
    if (self.targetMenu()) return .{ .target_row = self.selected };
    return self.results[self.selected];
}
fn add(self: *Overlay, a: Action) void {
    if (self.count == max_results) return;
    self.results[self.count] = a;
    self.count += 1;
}
pub fn filter(self: *Overlay, ws: *Workspace) void {
    self.first = 0;
    self.selected = 0;
    self.count = 0;
    const q = self.value();
    switch (self.mode) {
        .search => {
            const hits = if (std.mem.eql(u8, self.language_query, q)) self.language_hits else &.{};
            self.count = Search.collect(ws, self.scope, q, &self.commands, self.registry, hits, &self.results);
        },
        .references => for (self.language_hits, 0..) |hit, i| {
            if (ws.matching.find(hit.path, q) != null or (self.related and ws.matching.find(hit.name, q) != null)) self.add(.{ .language_hit = i });
        },
        .completion => for (self.choices, 0..) |_, i| self.add(.{ .complete = i }),
        .commands => {
            for (self.commands) |item| if (item.cmd != .commands and (ws.matching.find(item.name, q) != null or ws.matching.find(ui.i18n.text(item.name), q) != null or ws.matching.find(@tagName(item.cmd), q) != null or @import("zide_ui").KeyBinding.matches(item.shortcut, q))) self.add(.cmd(item.cmd));
        },
        .tabs => {
            for (ws.tabs.items, 0..) |*tab, i| if (!tab.start_page and ws.matching.find(tab.name(), q) != null) self.add(.{ .tab = i });
            for (@import("layout/panels.zig").tools) |tool| if (messages.matches(tool.labelId(), q)) self.add(.{ .dock = .{ .tab = tool } });
        },
        .quick => {
            if (ws.files.names.records.len != 0) {
                self.count = Search.find(ws, .files, q, self.commands[0..0], &self.results);
                return;
            }
            // A Linux tree may contain both Main.zig and main.zig. An
            // exact relative path must win over case-insensitive matches.
            if (q.len != 0) for (ws.entries(), 0..) |e, i| {
                if (!e.folder and std.mem.eql(u8, q, ws.relative(e.path))) self.add(.{ .entry = i });
            };
            for (ws.entries(), 0..) |e, i| {
                if (e.folder) continue;
                const relative = ws.relative(e.path);
                if (!std.mem.eql(u8, q, relative) and ws.matching.find(relative, q) != null) self.add(.{ .entry = i });
            }
        },
        .find => {
            self.matches = ws.matching.count(ws.doc().text(), q);
            if (self.matches > 0) _ = ws.doc().findMatching(q, false, true, ws.matching);
        },
        else => {},
    }
}

fn hasPalette(self: *const Overlay) bool {
    return switch (self.mode) {
        .search, .quick, .commands, .go_to, .tabs, .references => true,
        else => false,
    };
}

pub fn backdropBlur(self: *const Overlay) f32 {
    if (self.hasPalette()) return 0.56;
    return if (self.mode == .rename_view or self.mode == .format_input) 1.12 else 0;
}

fn notificationCopy(age: usize) Action {
    return .{ .copy_notification = age };
}

pub fn paint(self: *Overlay, c: Canvas, frame: *Frame, chrome: *Chrome, ws: *Workspace, view: *View, options: @import("../editor/options.zig"), info_style: HoverCard.Style) !void {
    const colors = c.colors();
    if (self.mode == .none) return;
    const p = if (c.controls.reduce_motion) 1 else ui.ease((c.time - self.opened) / 0.15);
    const offset = 6 * (1 - p);
    if (self.toolbar.isOpen()) {
        self.bounds = try Toolbar.paint(&self.toolbar, c, self.origin, Toolbar.titleCommand(self.mode), self.target, self.pin_target, frame, view, chrome.sound, options);
        return;
    }
    if (self.mode != .find) {
        c.controls.modal();
        if (self.mode == .completion or self.mode == .language_info) view.textCaret(c, ws.doc());
        _ = try c.hit(c.clip, .cmd(.dismiss), "");
        if (self.input() or self.mode == .rename_wait) {
            const dim: f32 = if (c.list.theme == .light) 0.23 else if (self.hasPalette()) 0.35 else 0.44;
            try c.fill(c.clip, alpha(rgb(0x02050a), dim * p), 0);
        }
    }
    if (self.hasPalette()) return self.palette(c, ws, p);
    switch (self.mode) {
        .format_input => self.bounds = try self.format_prompt.paint(c),
        .rename_symbol, .rename_wait, .rename_view, .remote_input => {
            const symbol = self.mode == .rename_symbol or self.mode == .rename_wait;
            const remote = self.mode == .remote_input;
            const b = ui.mid(c.clip, @min(if (remote) @as(f32, 540) else 400, c.clip.width - 24), 100);
            self.bounds = b;
            try c.popup(b);
            _ = try c.hit(b, .block, "");
            try c.strong(rect(b.x + 17, b.y + 8, b.width - 35, 24), if (symbol) translate(.rename_symbol) else if (remote) self.prompt.title() else translate(.rename_current_view), 13, colors.ink);
            try self.inputField(c, rect(b.x + 17, b.y + 31, b.width - 34, 37), if (symbol) translate(.symbol_new_name) else if (remote) self.prompt.hint() else translate(.enter_a_view_name));
            try c.hline(b.x + 12, b.y + 67, b.width - 24, colors.line);
            try c.label(rect(b.x + 17, b.y + 69, b.width - 34, 25), if (self.mode == .rename_wait) translate(.rename_checking) else if (symbol) translate(.rename_enter_preview) else translate(.enter_confirm_esc_cancel), 11.7, colors.sub);
        },
        .completion => try self.completionMenu(c),
        .language_info => try self.infoCard(c, info_style),
        .find => try self.findBar(c, view.bounds, offset),
        .notifications => self.bounds = try self.notifications.paint(c, if (self.owner == null) frame.bounds(.bottom).height else 0, offset, .{
            .block = .block,
            .clear = .cmd(.notifications_clear),
            .copy_error = notificationCopy,
            .dismiss = .cmd(.dismiss),
        }),
        else => {},
    }
}
fn infoCard(self: *Overlay, c: Canvas, style: HoverCard.Style) !void {
    const anchor = rect(self.origin.x, self.origin.y - 21, 1, 21);
    self.bounds = try HoverCard.draw(c, anchor, &self.info, style);
    _ = try c.hit(self.bounds, .block, "");
}
fn completionMenu(self: *Overlay, c: Canvas) !void {
    const colors = c.colors();
    const rows = @max(1, @min(8, self.count, ui.index(@max(1, c.clip.height - 28) / 26)));
    const w = @min(328, @max(1, c.clip.width - 16));
    const h = ui.f(rows) * 26 + 10;
    const x = std.math.clamp(self.origin.x, 8, @max(8, right(c.clip) - w - 8));
    const y = if (self.origin.y + h + 8 < bottom(c.clip)) self.origin.y else @max(4, self.origin.y - h - 24);
    const b = rect(x, y, w, h);
    self.bounds = b;
    try c.menuSurface(b, 6);
    _ = try c.hit(b, .block, "");
    if (self.selected < self.first) self.first = self.selected;
    if (self.selected >= self.first + rows) self.first = self.selected + 1 - rows;
    const radius = c.resolve(.menu_item, .{ .hovered = true }).corner(3);
    var highlight = c.clipped(b).listHighlight(@src(), .{ .radius = radius, .gap = 1 });
    for (0..@min(rows, self.count)) |j| {
        const i = self.first + j;
        const r = rect(x + 5, y + 5 + ui.f(j) * 26, w - 10, 25);
        const style = try c.menuCandidate(&highlight, r, .{ .result = i }, self.choices[i].label, self.selected == i, colors.menu_selection);
        try c.icon(rect(r.x + 5, r.y, 22, 25), .code, 14, c.list.theme.iconColor(.code));
        try c.fittedTitle(rect(r.x + 30, r.y, r.width - 35, 25), std.mem.trimStart(u8, self.choices[i].label, " "), style.font_size orelse 12.6, .code, style.color);
    }
    try highlight.paint();
}
fn chooseRow(self: *Overlay, c: Canvas, highlight: *ui.ListHighlight, row: ui.Rect, i: usize, tip: []const u8) !bool {
    const colors = c.colors();
    const active = self.selected == i;
    const heat = try c.listItem(highlight, row, .{ .result = i }, tip);
    if (active) try c.fill(row, if (self.hasPalette()) colors.selected else colors.menu_selection, highlight.options.radius);
    return active or heat > 0;
}
fn drawItem(c: Canvas, row: ui.Rect, item: Item, hot: bool) !void {
    const colors = c.colors();
    try c.icon(rect(row.x + 8, row.y, 25, row.height), item.icon, 15, item.iconColor(c.list.theme));
    const width = @ceil(c.font(.ui, 11.6).width(item.shortcut)) + 12;
    const show_keys = item.shortcut.len > 0 and row.width > width + 109;
    const space = row.width - 50 - (if (show_keys) width + 8 else 0);
    try c.fittedTitle(rect(row.x + 40, row.y, space, row.height), c.tr(item.name), 12.7, .ui, if (hot) colors.ink else colors.sub);
    if (show_keys) {
        const cap = rect(right(row) - width - 8, ui.cy(row) - 10, width, 20);
        try (ui.Keycap{ .label = item.shortcut, .compact = true, .size = 11.6, .ink = if (hot) colors.ink else colors.sub }).paint(c, cap, .{});
    }
}
pub fn inputField(self: *Overlay, c: Canvas, r: ui.Rect, placeholder: []const u8) !void {
    const colors = c.colors();
    const size: f32 = 14;
    const w = f(columns.width(self.value(), 0)) * columns.cellWidth(size);
    const start = @min(r.x, right(r) - w - 3);
    const local = c.clipped(r);
    if (self.len == 0) try local.label(r, placeholder, 13, if (self.hasPalette()) colors.sub else colors.muted) else {
        if (self.select_all) try local.fill(rect(start, ui.cy(r) - 10, w, 20), colors.selected, 2);
        try local.code(rect(start, r.y, w + 6, r.height), self.value(), size, colors.ink);
    }
    local.textCaret(start + w, ui.cy(r) - 8, 16);
    if (!self.select_all and (c.controls.reduce_motion or @sin((c.time - self.opened) * 5.5) > -0.25)) try local.fill(rect(start + w, ui.cy(r) - 8, 1.4, 16), colors.ink, 0);
}
fn scopes(self: *Overlay, c: Canvas, b: ui.Rect, indexing: bool) !void {
    const colors = c.colors();
    const track = rect(b.x + 14, b.y + 58, @min(336, b.width - 28), 28);
    try Search.scopes(c, track, self.scope, false);
    if (b.width > 472) {
        const left = right(track) + 10;
        const y = track.y + 1;
        try c.text(rect(left, y, right(b) - left - 21, 25), .{ .value = if (indexing) translate(.indexing) else try c.formatText(messages.message(.found), .{self.count}), .size = 11.5, .color = colors.sub, .right = true });
    }
}

fn fileTitle(c: Canvas, bounds: ui.Rect, name: []const u8, path: []const u8, color: ui.Color, folder_color: ui.Color) !void {
    const folder = std.fs.path.dirname(path) orelse "";
    if (folder.len == 0 or bounds.width < 150) return c.fittedTitle(bounds, name, 13, .strong, color);
    const gap = 14;
    const name_width = @ceil(c.font(.strong, 13).width(name)) + 2;
    const dir_width = @ceil(c.font(.ui, 12).width(folder)) + 2;
    const width = @min(name_width, @max(bounds.width * 0.58, bounds.width - gap - dir_width));
    try c.fittedTitle(rect(bounds.x, bounds.y, width, bounds.height), name, 13, .strong, color);
    try c.fittedTitle(rect(bounds.x + width + gap, bounds.y, bounds.width - width - gap, bounds.height), folder, 12, .ui, folder_color);
}

fn palette(self: *Overlay, c: Canvas, ws: *Workspace, reveal: f32) !void {
    const colors = c.colors();
    const offset = 6 * (1 - reveal);
    const go = self.mode == .go_to;
    const search = self.mode == .search;
    const preferred = if (search) std.math.clamp(c.clip.width * 0.72, 800, 1000) else 540;
    const w = @max(0, @min(preferred, c.clip.width - 24) - 10 * (1 - reveal));
    const extra: f32 = if (search and c.clip.height > 218) 42 else 0;
    const step: f32 = if (search) 29 else 35;
    const limit = @max(1, @min(if (search) @as(usize, 21) else 10, ui.index((c.clip.height - 95 - extra) / step)));
    const visible = @min(self.count, limit);
    // Reserve space while narrowing a query so the field and scope tabs stay put.
    const slots = if (search) @min(limit, @max(visible, 11)) else @max(1, visible);
    const h: f32 = if (go) 52 else 66 + extra + f(slots) * step;
    const top = @min(c.clip.height * (if (search) @as(f32, 0.105) else 0.135), c.clip.height - h - 12);
    const b = rect(ui.cx(c.clip) - w * 0.5, c.clip.y + @max(0, top - offset), w, h);
    self.bounds = b;
    try c.material(b, c.tone(0x25262c, 0xf3f5fa), 6, .popup, reveal);
    _ = try c.hit(b, .block, "");
    try c.icon(rect(b.x + 15, b.y + 5, 28, 42), if (go) .hash else if (self.mode == .commands) .command else .search, 18, if (go or self.mode == .commands) colors.ink else c.list.theme.iconColor(.search));
    const placeholder = if (self.mode == .references) (if (self.related) translate(.filter_related_definitions_or_paths) else translate(.filter_references_by_path)) else if (search) (if (w >= 435) translate(.search_files_symbols_or_actions) else translate(.search_action)) else if (go) translate(.enter_a_line_number) else if (self.mode == .commands) translate(.type_a_command) else if (self.mode == .tabs) translate(.find_a_tab_or_panel) else translate(.enter_a_file_name_or_path);
    var input_end = right(b) - 61;
    if (search) {
        const label = translate(.open_in_search_panel);
        const width = @ceil(c.font(.ui, 12.6).width(label)) + 43;
        const full = w >= width + 353;
        const button = rect(input_end - (if (full) width else 30), b.y + 11, if (full) width else 30, 30);
        input_end = button.x - 14;
        if (full) try c.textButton(button, .cmd(.search_panel), .{ .icon = .panel, .label = label }) else try c.tool(button, .cmd(.search_panel), .panel, label, false);
    }
    try self.inputField(c, rect(b.x + 49, b.y + 5, @max(0, input_end - b.x - 49), 42), placeholder);
    try Chrome.keycap(c, rect(right(b) - 52, b.y + 15, 34, 22), "Esc");
    if (!go) try c.hline(b.x + 17, b.y + 51, b.width - 34, alpha(colors.ink, 0.074));
    if (extra > 0) try self.scopes(c, b, ws.files.indexing());
    self.first = @min(self.first, self.count -| visible);
    if (self.selected < self.first) self.first = self.selected;
    if (self.selected >= self.first + limit) self.first = self.selected + 1 - limit;
    var highlight = c.clipped(b).listHighlight(@src(), .{ .id = @backingInt(self.mode), .radius = if (search) 5 else 9, .gap = 1 });
    for (0..visible) |j| {
        const i = self.first + j;
        const row = rect(b.x + 12, b.y + 58 + extra + f(j) * step, w - 24, step - 1);
        const tip = switch (self.results[i]) {
            .tab => |id| ws.tabs.items[id].path,
            .entry => |id| ws.entries()[id].path,
            .language_hit => |id| self.language_hits[id].path,
            else => "",
        };
        const hot = try self.chooseRow(c, &highlight, row, i, tip);
        switch (self.results[i]) {
            .language_hit => |idx| {
                const hit = self.language_hits[idx];
                const title = if (hit.name.len == 0) std.fs.path.basename(hit.path) else hit.name;
                const target = try c.format("{s}   ·   {d}:{d}", .{ if (hit.name.len == 0) std.fs.path.dirname(hit.path) orelse "" else std.fs.path.basename(hit.path), hit.position.line + 1, hit.position.character + 1 });
                const width = (row.width - 65) * 0.47;
                const icon = Icons.symbol(c.list.theme, hit.symbolKind());
                try c.icon(rect(row.x + 7, row.y, 24, row.height), if (hit.name.len == 0) .branch else icon.kind, 15, icon.color);
                try c.fittedTitle(rect(row.x + 40, row.y, width, row.height), title, 12.7, .code, colors.ink);
                try c.fittedTitle(rect(row.x + 50 + width, row.y, row.width - width - 58, row.height), target, 11.8, .ui, if (hot) colors.sub else colors.muted);
            },
            .remote_open => |idx| {
                const profile = (self.registry orelse continue).profile(idx) catch continue;
                try c.icon(rect(row.x + 8, row.y, 24, row.height), .server, 16, c.list.theme.iconColor(.server));
                try c.strong(rect(row.x + 40, row.y, row.width - 120, row.height), profile.name, 12.7, colors.ink);
                try c.label(rect(right(row) - 67, row.y, 60, row.height), profile.transport(), 11.6, colors.sub);
            },
            .command => |cmd| {
                const slot = Toolbar.commandIndex(cmd) orelse continue;
                try drawItem(c, row, self.commands[slot], hot);
            },
            .jump => |hit| {
                const sym = Search.lookup(ws, hit) orelse continue;
                const src = if (hit.open) ws.tabs.items[hit.file].path else ws.entries()[hit.file].path;
                const path = if (ws.multiple()) ws.relative(src) else std.fs.path.basename(src);
                const icon = Icons.symbol(c.list.theme, sym.kind);
                try c.icon(rect(row.x + 7, row.y, 24, row.height), icon.kind, 15, icon.color);
                const width = if (w > 380) row.width * 0.5 else row.width - 48;
                try c.code(rect(row.x + 40, row.y, width, row.height), sym.name, 12.8, colors.ink);
                if (w > 380) try c.text(rect(row.x + 48 + width, row.y, row.width - 64 - width, row.height), .{ .value = try c.format("{s}   ·   {d}", .{ path, sym.row + 1 }), .right = true, .size = 11.7, .color = if (hot) c.tone(0xe0eafa, 0x183858) else c.tone(0xb3bac6, 0x475569) });
            },
            .tab => |tab_id| {
                const doc = &ws.tabs.items[tab_id];
                const icon = Icons.document(c.list.theme, doc);
                try c.icon(rect(row.x + 7, row.y, 24, row.height), icon.kind, 15, icon.color);
                try fileTitle(c, rect(row.x + 40, row.y, row.width - 108, row.height), doc.name(), if (ws.multiple()) ws.relative(doc.path) else "", colors.ink, c.tone(0xb3bac6, 0x475569));
                try c.label(rect(right(row) - 63, row.y, 60, row.height), translate(.open), 11.6, if (hot) c.tone(0xe0eafa, 0x183858) else c.tone(0xb3bac6, 0x475569));
            },
            .dock => |d| {
                try c.icon(rect(row.x + 7, row.y, 24, row.height), d.tab.icon(), 15, c.list.theme.iconColor(d.tab.icon()));
                try c.label(rect(row.x + 40, row.y, row.width - 48, row.height), d.tab.label(), 13, colors.ink);
            },
            .entry => |idx| {
                const e = ws.entries()[idx];
                const info = if (ws.findTab(e.path)) |i_doc| Icons.document(c.list.theme, &ws.tabs.items[i_doc]) else Icons.file(c.list.theme, e.path);
                try c.icon(rect(row.x + 8, row.y, 25, row.height), info.kind, 16, info.color);
                try fileTitle(c, rect(row.x + 40, row.y, row.width - 56, row.height), e.name(), ws.relative(e.path), if (hot) colors.ink else colors.sub, if (hot) c.tone(0xe0eafa, 0x183858) else c.tone(0xb3bac6, 0x475569));
            },
            else => {},
        }
    }
    try highlight.paint();
    if (self.count == 0 and !go) try c.center(rect(b.x, b.y + 58 + extra, w, f(slots) * step), sharedText(.no_matches), 13, c.tone(0xb3bac6, 0x475569));
}
fn findBar(self: *Overlay, c: Canvas, editor: ui.Rect, offset: f32) !void {
    const colors = c.colors();
    const w = @min(390, editor.width - 20);
    const b = rect(right(editor) - w - 10, editor.y + 8 - offset, w, 43);
    self.bounds = b;
    try c.popup(b);
    _ = try c.hit(b, .block, "");
    try c.icon(rect(b.x + 10, b.y, 20, b.height), .search, 15, c.list.theme.iconColor(.search));
    try self.inputField(c, rect(b.x + 36, b.y, b.width - 170, b.height), translate(.find_in_file));
    try c.code(rect(right(b) - 122, b.y, 33, b.height), try c.format("{d}", .{self.matches}), 12, if (self.len > 0 and self.matches == 0) colors.red else colors.sub);
    try c.tool(rect(right(b) - 91, b.y + 8, 26, 27), .cmd(.find_prev), .up, translate(.previous_shift_enter), false);
    try c.tool(rect(right(b) - 64, b.y + 8, 26, 27), .cmd(.find_next), .down, translate(.next_enter), false);
    try c.flatTool(rect(right(b) - 33, b.y + 8, 26, 27), .cmd(.dismiss), .close, sharedText(.close_esc), false);
}
