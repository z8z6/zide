//! The panel holds selection and search data only. Connection lifetime is
//! independent of docking, visibility, and the number of views in the layer.
const translate = @import("../../strings.zig").tr;
const std = @import("std");
const Registry = @import("../../remote/registry.zig");
const Remote = @import("../../workspace/remote.zig");
const ui = @import("../interface.zig");
const Canvas = ui.Canvas;
const rect = ui.rect;
const right = ui.right;
const bottom = ui.bottom;
const Hub = @This();

pub const Page = enum { servers, proxies, ports, matches };
samples: @import("zide_ui").metrics.ProcessHistory = .{},
use_metrics: bool = false,
page: Page = .servers,
first: usize = 0,
selected: ?usize = null,
results: ?*Remote.Task = null,
completion: ?*Remote.Task = null,

pub fn deinit(self: *Hub, a: std.mem.Allocator) void {
    if (self.results) |task| task.destroy(a);
    if (self.completion) |task| task.destroy(a);
    self.* = .{};
}
pub fn show(self: *Hub, page: Page) void {
    self.first = 0;
    self.page = page;
}

fn button(c: Canvas, r: ui.Rect, cmd: ui.Command, title: []const u8, picked: bool) !void {
    const colors = c.colors();
    const top = try c.buttonFace(r, .cmd(cmd), title, .tool(c, picked));
    try c.center(top, title, 12, if (picked) colors.ink else colors.sub);
}

pub fn paint(self: *Hub, c: Canvas, b: ui.Rect, registry: *const Registry, remote: ?*Remote) !void {
    const colors = c.colors();
    if (b.width < 60 or b.height < 20) return;
    const x = b.x + 8;
    const end = right(b) - 6;
    try c.fill(rect(b.x, b.y, b.width, 34), colors.bar, 0);
    if (b.width > 204) {
        try c.icon(rect(x, b.y, 24, 34), .server, 16, c.list.theme.iconColor(.server));
        try c.strong(rect(x + 28, b.y, b.width - 153, 34), if (remote) |r| r.connection.profile.transport() else "SSH / WSL", 12.2, colors.ink);
    }
    try c.flatTool(rect(end - 102, b.y + 4, 24, 26), .cmd(.remote_quick), .server, translate(.quick_connect_without_saving), false);
    try c.flatTool(rect(end - 76, b.y + 4, 24, 26), .cmd(.remote_add), .plus, translate(.add_connection), false);
    try c.flatTool(rect(end - 50, b.y + 4, 24, 26), .cmd(.remote_reload), .refresh, translate(.reload_hosts_and_proxies), false);
    try c.flatTool(rect(end - 24, b.y + 4, 24, 26), .cmd(.remote_config), .settings, translate(.edit_connections_proxies_and_ports), false);
    var y = b.y + 39;
    if (remote) |r| {
        y = try status(c, rect(x, y, b.width - 16, 0), r, b.height);
    } else if (self.page != .proxies) {
        self.page = .servers;
    }
    const wsl = if (remote) |r| r.connection.profile.wsl else false;
    if (wsl and self.page == .ports) self.page = .servers;
    const tabs: f32 = if (wsl) 3 else if (remote != null) 4 else 2;
    const add = self.page == .ports or self.page == .proxies;
    const w = @min((b.width - (if (add) @as(f32, 48) else 22)) / tabs, 90);
    try button(c, rect(x, y, w, 24), .remote_servers, translate(.hosts), self.page == .servers);
    try button(c, rect(x + w + 2, y, w, 24), .remote_proxies, translate(.proxies), self.page == .proxies);
    if (remote != null) {
        if (!wsl) try button(c, rect(x + 2 * w + 4, y, w, 24), .remote_ports, translate(.ports), self.page == .ports);
        try button(c, rect(x + (tabs - 1) * (w + 2), y, w, 24), .remote_matches, translate(.results), self.page == .matches);
    }
    if (add) try c.tool(rect(end - 24, y, 24, 24), .cmd(if (self.page == .ports) .remote_forward else .remote_proxy_add), .plus, if (self.page == .ports) translate(.add_forwarding_rule_to_this_layer) else translate(.add_proxy), false);
    y += 30;
    try c.hline(b.x, y, b.width, colors.line);
    if (bottom(b) <= y + 4) return;
    const list = rect(b.x + 4, y + 4, b.width - 8, bottom(b) - y - 4);
    const local = c.clipped(list);
    switch (self.page) {
        .servers => try self.servers(local, list, registry),
        .proxies => try self.proxies(local, list, registry),
        .ports => if (remote) |r| try self.ports(local, list, r),
        .matches => try self.matches(local, list),
    }
}

fn status(c: Canvas, r: ui.Rect, client: *Remote, height: f32) !f32 {
    const colors = c.colors();
    var y = r.y;
    const color = stateColor(c.list.theme, client);
    const label = stateLabel(client);
    const p = client.connection.profile;
    const connecting = client.state == .connecting or client.state == .retrying;
    const pulse = if (connecting and !c.controls.reduce_motion) 0.7 + 0.3 * @sin(c.time * 5) else 1;
    try c.fill(rect(r.x + 2, y + 10, 7, 7), ui.alpha(color, pulse), 4);
    const label_width = @min(r.width * 0.48, @max(62, c.font(.ui, 11.8).width(label) + 5));
    const x = right(r) - 34 - label_width;
    try c.fittedTitle(rect(r.x + 17, y, @max(1, x - r.x - 20), 26), p.name, 12.7, .strong, colors.ink);
    try c.fittedTitle(rect(x, y, label_width, 26), label, 11.8, .ui, color);
    const active = client.state != .offline;
    try c.tool(rect(right(r) - 27, y, 26, 26), .cmd(if (active) .remote_disconnect else .remote_reconnect), if (active) .stop else .refresh, if (active) translate(.disconnect_files_and_stop_port_forwarding) else translate(.reconnect), false);
    y += 27;
    if (height < 163) return y + 3;
    const route = if (client.connection.proxy) |proxy| proxy.id else if (p.jump != null) "Jump" else p.transport();
    const mode = if (p.mode == .agent) "Agent" else "SFTP";
    const caption = if (client.active()) |op|
        try c.format("{s}   ·   {s}…", .{ mode, @tagName(op) })
    else if (client.state == .online)
        try c.format("{s}   ·   {s}   ·   {d} ms", .{ mode, route, client.latency_ms })
    else
        try c.format("{s}   ·   {s}", .{ mode, route });
    try c.label(rect(r.x + 2, y, r.width - 64, 21), caption, 11.5, colors.muted);
    try c.tool(rect(right(r) - 55, y - 1, 24, 23), .cmd(.remote_search), .search, translate(.search_remote_file_contents), false);
    try c.tool(rect(right(r) - 27, y - 1, 24, 23), .cmd(.new_terminal), .terminal, translate(.new_ssh_terminal), false);
    y += 25;
    if (height > 230) if (client.last_stats) |sample| {
        _ = try c.button(rect(r.x, y, r.width, 24), .cmd(.remote_metrics), translate(.switch_between_local_and_remote_performance_in_title));
        const cpu = if (client.cpu) |usage| try c.format("{d:.1}%", .{usage}) else "…";
        const used = sample.total_memory -| sample.available_memory;
        const gib = 1024 * 1024 * 1024;
        try c.label(rect(r.x + 2, y, r.width - 4, 19), try c.format("CPU  {s}     RAM  {d:.1} / {d:.1} GiB", .{ cpu, ui.f(used) / gib, ui.f(sample.total_memory) / gib }), 11.3, colors.aqua);
        try c.fill(rect(r.x + 2, y + 21, r.width - 4, 2), colors.edge, 1);
        try c.fill(rect(r.x + 2, y + 21, (r.width - 4) * ui.f(used) / ui.f(@max(sample.total_memory, 1)), 2), colors.aqua, 1);
        y += 31;
    };
    return y;
}

pub fn stateLabel(r: *const Remote) []const u8 {
    return switch (r.state) {
        .online => translate(.connected),
        .offline => translate(.offline),
        .connecting => translate(.connecting),
        .retrying => translate(.reconnecting),
    };
}
pub fn stateColor(theme: ui.Theme, r: *const Remote) ui.Color {
    const colors = theme.colors();
    return switch (r.state) {
        .online => colors.success,
        .offline => colors.red,
        .connecting, .retrying => colors.gold,
    };
}

fn range(self: *Hub, b: ui.Rect, count: usize) usize {
    const rows = @max(1, ui.index(b.height / 45));
    self.first = @min(self.first, count -| rows);
    return @min(count, self.first + rows + 1);
}
fn row(self: *Hub, b: ui.Rect, i: usize) ui.Rect {
    return rect(b.x, b.y + 45 * ui.f(i - self.first), b.width, 43);
}
fn servers(self: *Hub, c: Canvas, b: ui.Rect, registry: *const Registry) !void {
    const colors = c.colors();
    if (registry.count() == 0) {
        const w = @min(176, b.width - 12);
        const area = rect(ui.cx(b) - w / 2, b.y + @min(36, b.height * 0.12), w, 30);
        try c.border(area, colors.edge, 5, c.tone(0x282a2d, 0xfdfefe));
        try button(c, area, if (registry.loaded) .remote_add else .remote_config, if (registry.loaded) translate(.add_ssh_connection) else translate(.check_remotes_json), false);
        if (!registry.loaded) try c.center(rect(b.x, bottom(area) + 5, b.width, 22), translate(.could_not_read_connection_settings), 11.5, colors.red);
        return;
    }
    const end = self.range(b, registry.count());
    var highlight = c.clipped(b).listHighlight(@src(), .{ .gap = 2 });
    for (self.first..end) |i| {
        const p = try registry.profile(i);
        const r = self.row(b, i);
        if (self.selected == i) try c.fill(r, c.colors().selected, 4);
        const heat = try c.listItem(&highlight, r, .{ .remote_select = i }, translate(.double_click_to_open_a_remote_layer));
        try c.icon(rect(r.x + 4, r.y, 29, 43), if (p.workspace == null) .server else .folder, 16, c.list.theme.iconColor(if (p.workspace == null) .server else .folder));
        const w = @max(1, r.width - 95);
        try c.strong(rect(r.x + 36, r.y + 2, w, 21), p.name, 12.3, ui.mix(colors.sub, colors.ink, 0.7 + heat * 0.3));
        const route = try registry.settings.route(p);
        const hint = if (p.wsl) "WSL" else if (route) |proxy| proxy.id else if (p.jump != null) "Jump" else if (i >= registry.settings.connections.len) "SSH config" else "SSH";
        try c.label(rect(r.x + 36, r.y + 21, w, 18), try c.format("{s}   ·   {s}", .{ hint, p.workspace orelse if (p.wsl) "~" else p.host }), 11.1, colors.muted);
        try c.tool(rect(right(r) - 56, r.y + 8, 26, 26), .{ .remote_shell = i }, .terminal, translate(.open_interactive_ssh_terminal), false);
        try c.tool(rect(right(r) - 28, r.y + 8, 26, 26), .{ .remote_open = i }, .folder_open, translate(.open_remote_layer), false);
    }
    try highlight.paint();
}

pub fn proxyId(registry: *const Registry, i: usize) !?[]const u8 {
    return switch (i) {
        0 => null,
        1 => "direct",
        2 => "system",
        else => if (i - 3 < registry.settings.proxies.len) registry.settings.proxies[i - 3].id else error.UnknownProxy,
    };
}

fn proxies(self: *Hub, c: Canvas, b: ui.Rect, registry: *const Registry) !void {
    const colors = c.colors();
    const end = self.range(b, 3 + registry.settings.proxies.len);
    var highlight = c.clipped(b).listHighlight(@src(), .{ .gap = 2 });
    for (self.first..end) |i| {
        const id = try proxyId(registry, i);
        const active = std.mem.eql(u8, registry.settings.default_proxy orelse "", id orelse "");
        const item = self.row(b, i);
        if (active) try c.fill(item, c.colors().selected, 4);
        _ = try c.listItem(&highlight, item, .{ .remote_proxy = i }, translate(.set_as_default_route_for_new_connections));
        const name = switch (i) {
            0 => translate(.use_openssh_configuration),
            1 => translate(.direct),
            2 => translate(.system_proxy),
            else => id.?,
        };
        const detail = switch (i) {
            0 => translate(.use_settings_from_the_ssh_host_alias),
            1 => translate(.ignore_proxy_in_ssh_alias),
            2 => translate(.windows_manual_or_automatic),
            else => blk: {
                const p = registry.settings.proxies[i - 3];
                break :blk try c.format("{s}  ·  {s}:{d}{s}", .{ @tagName(p.type), p.host, p.port, if (p.credentials) translate(.credentials) else "" });
            },
        };
        try c.icon(rect(item.x + 3, item.y, 29, 43), if (active) .check_circle else .server, 15, if (active) colors.success else c.list.theme.iconColor(.server));
        try c.strong(rect(item.x + 36, item.y + 1, item.width - 42, 22), name, 12.3, colors.ink);
        try c.label(rect(item.x + 36, item.y + 21, item.width - 42, 19), detail, 11.2, colors.muted);
    }
    try highlight.paint();
}

fn ports(self: *Hub, c: Canvas, b: ui.Rect, r: *Remote) !void {
    const colors = c.colors();
    const rules = r.rules;
    if (rules.len == 0) {
        try c.center(rect(b.x, b.y + 10, b.width, 24), translate(.no_ports_forwarded), 12, colors.sub);
        return button(c, rect(b.x + 10, b.y + 37, b.width - 20, 26), .remote_forward, translate(.add_forwarding_rule), true);
    }
    const end = self.range(b, rules.len);
    var highlight = c.clipped(b).listHighlight(@src(), .{ .gap = 2 });
    for (self.first..end) |i| {
        const rule = rules[i];
        const item = self.row(b, i);
        const t = r.tunnels[i];
        const active = t.child != null;
        const color = if (t.state == .failed) colors.red else if (active) colors.aqua else colors.muted;
        const hint = if (active) translate(.stop_forwarding) else translate(.start_forwarding);
        _ = try c.listItem(&highlight, item, .{ .remote_tunnel = i }, hint);
        try c.icon(rect(item.x + 4, item.y, 28, item.height), if (active) .stop else .play_outline, 15, if (active or t.state == .failed) color else c.list.theme.iconColor(.play_outline));
        const kind = switch (rule.type) {
            .local => translate(.local),
            .remote => translate(.remote),
            .dynamic => translate(.dynamic_socks),
        };
        try c.strong(rect(item.x + 36, item.y + 1, item.width - 42, 21), try c.format("{s}  ·  127.0.0.1:{d}", .{ kind, rule.port }), 12, colors.ink);
        const target = if (rule.type == .dynamic) "SOCKS5" else try c.format("{s}:{d}", .{ rule.host, rule.target });
        const state = switch (t.state) {
            .off => translate(.disabled),
            .starting => translate(.starting),
            .running => translate(.running),
            .failed => translate(.failed_or_stopped),
        };
        try c.label(rect(item.x + 36, item.y + 20, item.width - 42, 21), try c.format("{s}   ·   {s}", .{ state, target }), 11.4, color);
    }
    try highlight.paint();
}

fn matches(self: *Hub, c: Canvas, b: ui.Rect) !void {
    const colors = c.colors();
    const task = self.results orelse return button(c, rect(b.x + 10, b.y + 12, b.width - 20, 28), .remote_search, translate(.search_remote_files), true);
    const results = (try task.result).search;
    const hits = results.items;
    const desc = try c.format("{s}   ·   {d}{s}", .{ task.request.search, hits.len, if (results.truncated) translate(.partial_results) else "" });
    try c.label(rect(b.x + 8, b.y, b.width - 16, 22), desc, 11.6, colors.muted);
    const body = rect(b.x, b.y + 24, b.width, b.height - 24);
    if (body.height < 1) return;
    const end = self.range(body, hits.len);
    var highlight = c.clipped(body).listHighlight(@src(), .{ .gap = 2 });
    for (self.first..end) |i| {
        const hit = hits[i];
        const item = self.row(body, i);
        _ = try c.listItem(&highlight, item, .{ .remote_hit = i }, hit.path);
        try c.strong(rect(item.x + 8, item.y, item.width - 16, 21), try c.format("{s}  ·  {d}", .{ hit.path, hit.row + 1 }), 12, colors.sub);
        try c.code(rect(item.x + 8, item.y + 20, item.width - 16, 20), hit.preview, 11.5, colors.muted);
    }
    try highlight.paint();
}
