//! Search opened buffers and the project index without copying filenames or
//! source text into the result list. A live buffer shadows its on-disk entry.
const translate = @import("../../strings.zig").tr;
const std = @import("std");
const ui = @import("../interface.zig");
const Workspace = @import("../../editor/workspace.zig");
const Symbol = @import("../../editor/catalog.zig").Symbol;
const Action = ui.Action;
const Match = @import("../../matching.zig");

pub const limit = 256;
const Hit = @import("../../lsp/client.zig").Hit;
const Registry = @import("../../remote/registry.zig");

pub fn usesProfiles(scope: ui.Scope, q: []const u8) bool {
    return q.len > 0 and (scope == .all or scope == .actions);
}

/// Both surfaces use exactly the same ranking, profile matches, and
/// workspace-symbol precedence. Actions borrow indices until the next edit.
pub fn collect(ws: *Workspace, scope: ui.Scope, q: []const u8, commands: anytype, registry: ?*const Registry, hits: []const Hit, out: *[limit]Action) usize {
    var count: usize = 0;
    if (usesProfiles(scope, q)) if (registry) |profiles| {
        for (0..profiles.count()) |i| {
            const p = profiles.profile(i) catch continue;
            if (ws.matching.find(p.name, q) != null or ws.matching.find(p.host, q) != null or ws.matching.equal(q, p.transport())) {
                out[count] = .{ .remote_open = i };
                count += 1;
                if (count == 32) break;
            }
        }
    };
    const capacity = switch (scope) {
        .symbols => @as(usize, limit),
        .all => @as(usize, 8),
        else => @as(usize, 0),
    };
    var accepted: [limit]Hit = undefined;
    var used: usize = 0;
    for (hits, 0..) |hit, i| {
        if (used == capacity or q.len < 2) break;
        if (!ws.matching.ignore_case and rank(hit.name, q, ws.matching) == 0) continue;
        accepted[used] = hit;
        used += 1;
        out[count] = .{ .language_hit = i };
        count += 1;
    }
    if (count == limit) return count;
    const n = find(ws, scope, q, commands, out[count..]);
    if (used == 0) return count + n;
    for (out[count..][0..n]) |action| {
        if (action == .jump and shadowed(ws, action.jump, accepted[0..used])) continue;
        out[count] = action;
        count += 1;
    }
    return count;
}

fn shadowed(ws: *Workspace, where: ui.Location, hits: []const Hit) bool {
    const symbol = lookup(ws, where) orelse return false;
    const path = if (where.open) ws.tabs.items[where.file].path else ws.entries()[where.file].path;
    for (hits) |hit| {
        if (hit.position.line == symbol.row and std.mem.eql(u8, hit.name, symbol.name) and ws.folders.equal(path, hit.path)) return true;
    }
    return false;
}

pub fn nextScope(current: ui.Scope, reverse: bool) ui.Scope {
    const i: usize = @backingInt(current);
    return @fromBackingInt(@intCast((i + @as(usize, if (reverse) 3 else 1)) % 4));
}

pub fn scopes(c: ui.Canvas, b: ui.Rect, selected: ui.Scope, panel: bool) !void {
    const labels = [_][]const u8{ "全部", "文件", "符号", "操作" };
    const icons = [_]ui.Icon{ .search, .files, .code, .command };
    var items: [labels.len]ui.Canvas.Segment = undefined;
    var compact = false;
    for (labels) |label| {
        if (c.font(.ui, 12).width(c.tr(label)) + 12 > b.width / ui.f(labels.len)) compact = true;
    }
    for (&items, labels, icons, 0..) |*item, label, icon, i| {
        const scope: ui.Scope = @fromBackingInt(@intCast(i));
        item.* = .{
            .action = if (panel) .{ .search_item = .{ .scope = scope } } else .{ .search_scope = scope },
            .label = if (compact) "" else c.tr(label),
            .icon = if (compact) icon else null,
            .tip = if (compact) c.tr(label) else translate(.change_search_scope_tab),
        };
    }
    try c.segments(b, &items, @backingInt(selected));
}

pub fn lookup(ws: *Workspace, hit: ui.Location) ?Symbol {
    if (hit.open) {
        if (hit.file >= ws.tabs.items.len) return null;
        const doc = &ws.tabs.items[hit.file];
        if (hit.symbol >= doc.index.symbols.items.len) return null;
        const sym = doc.index.symbols.items[hit.symbol];
        return .{ .name = sym.name(doc), .row = sym.row, .kind = sym.kind };
    }
    if (hit.file >= ws.entries().len) return null;
    const list = ws.entries()[hit.file].catalog.symbols;
    return if (hit.symbol < list.len) list[hit.symbol] else null;
}
/// Resolve the current declaration again after opening the document.
pub fn position(ws: *Workspace, symbol: Symbol) !void {
    try ws.update();
    const active = ws.doc();
    var target = active.startOf(@min(symbol.row, active.lineCount() - 1));
    for (active.index.symbols.items) |candidate| {
        if (!std.mem.eql(u8, candidate.name(active), symbol.name)) continue;
        target = candidate.start;
        if (candidate.row == symbol.row) break;
    }
    active.jump(target);
}

fn rank(text: []const u8, q: []const u8, matching: Match) usize {
    if (q.len == 0) return 1;
    if (matching.equal(text, q)) return 150;
    if (matching.find(text, q)) |at| return if (at == 0) 112 else @as(usize, 92) - @min(24, at);
    if (q.len < 2 or q.len > 64) return 0;
    var match: usize = 0;
    var bonus: usize = 0;
    for (text, 0..) |ch, i| {
        if (!std.ascii.isAscii(q[match])) return 0;
        if (ch != q[match] and !(matching.ignore_case and std.ascii.toLower(ch) == std.ascii.toLower(q[match]))) continue;
        if (i == 0 or !std.ascii.isAlphanumeric(text[i - 1]) or std.ascii.isUpper(ch)) bonus += 3;
        match += 1;
        if (match == q.len) return @as(usize, 36) + @min(15, bonus);
    }
    return 0;
}
const Ranked = struct {
    actions: []Action,
    workspace: *Workspace,
    query: []const u8,
    opened: []const usize = &.{},
    scores: [limit]usize = undefined,
    n: usize = 0,
    pub fn addFile(self: *Ranked, id: usize, candidate: usize) bool {
        // The packed index stores case-folded paths. In strict mode recheck
        // surviving candidates against the original spelling before ranking.
        var score = candidate;
        if (!self.workspace.matching.ignore_case and self.query.len != 0) {
            const entry = &self.workspace.entries()[id];
            score = self.matchScore(entry.name());
            if (score == 0) {
                const path = self.workspace.relative(entry.path);
                var i: usize = 0;
                for (path) |ch| {
                    const wanted = self.query[i];
                    if (ch == wanted or (std.fs.path.isSep(ch) and std.fs.path.isSep(wanted))) i += 1;
                    if (i == self.query.len) break;
                }
                if (i != self.query.len) return true;
                score = @min(candidate, 35);
            }
        }
        if (std.mem.findScalar(usize, self.opened, id) == null) self.add(.{ .entry = id }, score, if (score == 1) 2 else 7);
        if (score == 1) return self.n < self.actions.len;
        return score < 112 or self.canImprove(score);
    }
    fn matchScore(self: *const Ranked, text: []const u8) usize {
        return rank(text, self.query, self.workspace.matching);
    }
    pub fn canImprove(self: *const Ranked, score: usize) bool {
        return self.n < self.actions.len or (self.n > 0 and self.scores[self.n - 1] < score + 7);
    }
    fn add(self: *Ranked, a: Action, score: usize, bonus: usize) void {
        if (score == 0) return;
        const key = score + bonus;
        if (self.actions.len == 0 or (self.n == self.actions.len and key <= self.scores[self.n - 1])) return;
        var i = self.n;
        while (i > 0 and key > self.scores[i - 1]) : (i -= 1) {
            if (i < self.actions.len) {
                self.actions[i] = self.actions[i - 1];
                self.scores[i] = self.scores[i - 1];
            }
        }
        if (i >= self.actions.len) return;
        self.actions[i] = a;
        self.scores[i] = key;
        self.n = @min(self.actions.len, self.n + 1);
    }
};
pub fn find(ws: *Workspace, scope: ui.Scope, q: []const u8, commands: anytype, out: []Action) usize {
    const sample = @import("zide_ui").Memory.probe(ws.allocator, .workspace);
    defer sample.end();
    var result = Ranked{ .actions = out[0..@min(limit, out.len)], .workspace = ws, .query = q };
    const files = scope == .all or scope == .files;
    const symbols = scope == .symbols or (scope == .all and q.len > 0);
    var opened: [Workspace.max_documents]usize = undefined;
    var n_open: usize = 0;
    for (ws.tabs.items, 0..) |*doc, i| {
        if (doc.start_page) continue;
        if (ws.findEntry(doc.path)) |id| {
            opened[n_open] = id;
            n_open += 1;
        }
        if (files) result.add(.{ .tab = i }, @max(result.matchScore(doc.name()), result.matchScore(ws.relative(doc.path)) -| 19), if (i == ws.active) 18 else 15);
        if (symbols) for (doc.index.symbols.items, 0..) |symbol, j| {
            result.add(.{ .jump = .{ .open = true, .file = i, .symbol = j } }, result.matchScore(symbol.name(doc)), if (i == ws.active) 11 else 5);
        };
    }
    if (scope == .all or scope == .actions) {
        for (commands) |item| {
            if (item.cmd == .search_all or item.cmd == .search_panel) continue;
            const score = @max(result.matchScore(item.name), result.matchScore(ui.i18n.text(item.name)), result.matchScore(@tagName(item.cmd)), result.matchScore(item.shortcut));
            result.add(.cmd(item.cmd), score, if (q.len == 0 and scope == .all) 0 else 4);
        }
    }
    if (ws.files.names.records.len != 0 and q.len <= 4096) {
        if (files) {
            var buf: [4096]u8 = undefined;
            result.opened = opened[0..n_open];
            ws.files.names.search(@import("../../index/names.zig").Query.init(q, &buf), &result);
        }
        // Language servers supply workspace symbols on large projects. Do not
        // enumerate and parse every closed source file on each keystroke.
        return result.n;
    }
    for (ws.entries(), 0..) |*entry, i| {
        if (entry.folder or std.mem.findScalar(usize, opened[0..n_open], i) != null) continue;
        if (files) result.add(.{ .entry = i }, @max(result.matchScore(entry.name()), result.matchScore(ws.relative(entry.path)) -| 20), if (q.len == 0) 2 else 7);
        if (symbols) for (entry.catalog.symbols, 0..) |symbol, j| {
            result.add(.{ .jump = .{ .open = false, .file = i, .symbol = j } }, result.matchScore(symbol.name), 0);
        };
    }
    return result.n;
}
test "file and symbol matches prefer exact names and initials over interior matches" {
    try std.testing.expect(rank("main.zig", "main", .{}) > rank("domain.zig", "main", .{}));
    try std.testing.expect(rank("renderFrame", "rF", .{}) > rank("transfer", "rF", .{}));
    try std.testing.expect(rank("打开文件", "文件", .{}) > 0);
    try std.testing.expectEqual(0, rank("hello", "对应", .{}));
    try std.testing.expectEqual(0, rank("renderFrame", "RF", .{ .ignore_case = false }));
    try std.testing.expect(rank("renderFrame", "rF", .{ .ignore_case = false }) > 0);
}

test "the same packed index honors case changes and skips the empty editor" {
    const t = std.testing;
    const a = t.allocator;
    var ws: Workspace = .{ .allocator = a, .io = t.io };
    defer ws.deinit();
    try ws.newDraft(.zig);
    try ws.close(0);
    for ([_][]const u8{ "src\\RenderFrame.cpp", "src\\renderBuffer.cpp", "docs\\École.md" }) |path| {
        try ws.files.list.append(a, .{ .path = try a.dupe(u8, path), .parent = null, .root_id = 0, .depth = 0, .folder = false });
    }
    ws.files.names = try @import("../../index/names.zig").build(a, ws.entries(), &ws.folders);
    var actions: [8]Action = undefined;
    const cmds: []const @import("../commands/toolbar.zig").Item = &.{};
    try t.expectEqual(3, find(&ws, .files, "", cmds, &actions));
    try t.expectEqual(2, find(&ws, .files, "render", cmds, &actions));
    try t.expectEqual(1, find(&ws, .files, "école", cmds, &actions));
    ws.matching.ignore_case = false;
    try t.expectEqual(0, find(&ws, .files, "école", cmds, &actions));
    try t.expectEqual(1, find(&ws, .files, "Render", cmds, &actions));
    try t.expectEqual(0, actions[0].entry);
    try t.expectEqual(1, find(&ws, .files, "src/render", cmds, &actions));
    try t.expectEqual(1, actions[0].entry);
    try t.expectEqual(0, find(&ws, .files, "RENDER", cmds, &actions));
}
