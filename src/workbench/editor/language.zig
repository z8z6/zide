//! Workbench adapter. Protocol and process code have no dependency on panels,
//! overlays or the application. Only the latest matching ticket may move a caret.
const std = @import("std");
const Session = @import("../../lsp/session.zig");
const Manager = @import("../../lsp/manager.zig");
const wire = @import("../../lsp/protocol.zig");
const ZigC = @import("../../lsp/zig_c.zig");
const Related = @import("../../lsp/related.zig");
const Client = Session.Client;
const App = @import("../app.zig");
const Layer = @import("../layers.zig").Layer;
const ui = @import("../interface.zig");
const Doc = @import("../../editor/document.zig");
const FileLanguage = @import("../../languages/registry.zig").Language;
const paths = @import("../../remote/path.zig");
const Language = @This();

manager: Manager = .{},
eval_until: u64 = 0,
eval_serial: u64 = 0,
native: ?struct { task: *ZigC.Task, target: Client.Target } = null,
relation: ?struct {
    target: Client.Target,
    task: ?*Related.Task,
    fallback: Client.Action,
    notify_after: ?f32,
} = null,
hover: @import("code_hover.zig") = .{},
selection: ?*Session.Result = null,
search: [256]u8 = undefined,
search_len: usize = 0,
search_after: ?u64 = null,
trigger: ?Client.Target = null,
trigger_at: u64 = 0,
choices: [128]wire.Completion = undefined,
choice_count: usize = 0,
choice_target: Client.Target = .{ .uid = 0, .revision = 0 },

pub fn deinit(self: *Language, a: std.mem.Allocator) void {
    if (self.native) |job| job.task.destroy();
    if (self.relation) |job| if (job.task) |task| task.destroy();
    if (self.selection) |item| item.destroy();
    self.manager.deinit(a);
}

pub fn request(app: *App, action: Client.Action) !void {
    const layer = app.layer;
    const ws = &layer.ws;
    const manager = &layer.language.manager;
    manager.settings = &app.language_settings;
    if (Manager.serviceFor(ws, ws.doc()) == null) {
        if (ws.doc().untitled and !ws.doc().start_page) return app.tell(false, "请先保存文件，再使用语言服务", .{});
        if (ws.remote() != null) return app.tell(false, "远程文件暂不支持此语言操作", .{});
        return app.tell(false, "当前文件不支持语言服务", .{});
    }
    layer.language.trigger = null;
    if (layer.language.native) |old| {
        old.task.destroy();
        layer.language.native = null;
    }
    if (action == .definition) {
        if (ZigC.start(app.allocator, ws, &app.language_settings.values, app.process.environ_map) catch null) |task| {
            manager.cancel();
            const doc = ws.doc();
            layer.language.native = .{ .task = task, .target = .{
                .uid = doc.uid,
                .revision = doc.revision,
                .offset = doc.caret.pos,
                .ticket = manager.ticket,
            } };
            return;
        }
    }
    try requestServer(app, action);
}

fn requestServer(app: *App, action: Client.Action) !void {
    const layer = app.layer;
    layer.language.manager.request(&layer.ws, app.process.environ_map, layer.ordinal, action, "", false) catch |err| {
        if (err == error.LanguageUnavailable) return app.tell(true, "语言服务不可用，请检查工具路径或重启语言服务", .{});
        return err;
    };
}

fn startsCompletion(lang: FileLanguage, left: []const u8) bool {
    if (left.len == 0) return false;
    const ch = left[left.len - 1];
    return switch (lang) {
        .html, .xml => ch == '<' or ch == '=' or ch == '&' or std.mem.endsWith(u8, left, "</"),
        .css => ch == '.' or ch == '#' or ch == ':' or ch == '@' or std.mem.endsWith(u8, left, "--"),
        .markdown => blk: {
            if (std.mem.endsWith(u8, left, "][")) break :blk true;
            if (ch != '#') break :blk false;
            const start = if (std.mem.findScalarLast(u8, left, '\n')) |i| i + 1 else 0;
            const line = left[start..];
            const link = std.mem.findLast(u8, line, "](") orelse break :blk false;
            break :blk std.mem.findAny(u8, line[link + 2 ..], ") \t") == null;
        },
        .json => blk: {
            if (ch == ':') break :blk true;
            if (ch == '/') {
                const last_quote = std.mem.findScalarLast(u8, left, '"') orelse break :blk false;
                break :blk left[last_quote + 1] == '#' and std.mem.findScalar(u8, left[last_quote + 1 ..], '\n') == null;
            }
            if (ch != '"') return false;
            const before = std.mem.trimEnd(u8, left[0 .. left.len - 1], " \t\r\n");
            break :blk before.len == 0 or std.mem.findScalar(u8, "{,[:", before[before.len - 1]) != null;
        },
        .toml => ch == '[' or ch == '.',
        .yaml => ch == '*' or ch == '!',
        .cmake => ch == '(' or std.mem.endsWith(u8, left, "${"),
        .assembly => ch == '.' or ch == '%' or (ch == ' ' and left.len > 1 and std.ascii.isAlphanumeric(left[left.len - 2])),
        .go, .csharp, .typescript => ch == '.',
        .rust => ch == '.' or std.mem.endsWith(u8, left, "::"),
        .shell, .powershell => ch == '$' or std.mem.endsWith(u8, left, "${"),
        .csv => ch == ',' or ch == '\t',
        .gradle => ch == '.' or ch == '"' or ch == '\'',
        .maven => ch == '<' or std.mem.endsWith(u8, left, "${"),
        .llvm_ir, .mir, .mlir => std.mem.findScalar(u8, "%@.!#^", ch) != null,
        .plain, .zss => false,
        else => ch == '.' or std.mem.endsWith(u8, left, "->") or std.mem.endsWith(u8, left, "::"),
    };
}

fn continuesCompletion(lang: FileLanguage, ch: u8) bool {
    if (std.ascii.isAlphanumeric(ch) or ch == '_') return true;
    return switch (lang) {
        .html, .xml, .css, .markdown, .json, .toml, .yaml, .powershell, .shell, .gradle, .maven, .llvm_ir, .mlir, .mir => ch == '-' or ch >= 128,
        else => false,
    };
}

test "completion triggers match document syntax and ignore prose punctuation" {
    const t = std.testing;
    for ([_]struct { FileLanguage, []const u8 }{
        .{ .cpp, "ptr->" }, .{ .zig, "self." },    .{ .zon, ".{ ." },   .{ .toml, "[package." },
        .{ .html, "<" },    .{ .xml, "</" },       .{ .css, "color:" }, .{ .markdown, "[intro](#" },
        .{ .json, "{ \"" }, .{ .yaml, "item: *" }, .{ .cmake, "${" },   .{ .assembly, "%" },
    }) |case| try t.expect(startsCompletion(case[0], case[1]));
    try t.expect(!startsCompletion(.markdown, "A sentence."));
    try t.expect(startsCompletion(.markdown, "[guide](guide.md#"));
    try t.expect(!startsCompletion(.markdown, "#"));
    try t.expect(startsCompletion(.json, "\"$ref\": \"#/"));
    try t.expect(!startsCompletion(.json, "\"https:/"));
    try t.expect(!startsCompletion(.assembly, "   "));
    try t.expect(!startsCompletion(.json, "\"value\""));
    try t.expect(!startsCompletion(.html, "<!-- Comment -->"));
    try t.expect(continuesCompletion(.css, '-'));
    try t.expect(!continuesCompletion(.cpp, '-'));
}

pub fn typed(self: *Language, doc: *const Doc, before: u64, from: usize, now: u64) void {
    const previous = self.trigger orelse self.manager.completing;
    self.trigger = null;
    self.trigger_at = 0;
    const left = doc.text()[0..doc.caret.pos];
    if (left.len == 0) return;
    const ch = left[left.len - 1];
    if (!startsCompletion(doc.index.lang, left)) {
        // The user continued typing before the response arrived. Reschedule
        // once for the latest snapshot, without showing outdated candidates.
        const pending = previous orelse return;
        if (pending.uid != doc.uid or pending.revision != before or pending.offset != from or !continuesCompletion(doc.index.lang, ch)) return;
        self.trigger_at = now + 50;
    }
    self.trigger = .{ .uid = doc.uid, .revision = doc.revision, .offset = doc.caret.pos };
}
pub fn cancel(self: *Language) void {
    if (self.native) |job| job.task.cancel();
    if (self.relation) |job| if (job.task) |task| task.cancel();
    self.hover.dismiss(&self.manager);
    self.trigger = null;
    self.manager.cancel();
}

pub fn dismissHover(self: *Language, owner: ?ui.Dock.Id) void {
    if (self.hover.owner == owner) self.hover.dismiss(&self.manager);
}

/// Further identifier characters only narrow the current popup. Keep using
/// the same immutable insertion strings, advancing replacement ends in bytes.
pub fn refine(app: *App, doc: *const Doc, before: u64, from: usize) void {
    const self = &app.layer.language;
    const target = self.choice_target;
    const end = doc.caret.pos;
    if (target.uid != doc.uid or target.ticket != self.manager.ticket or target.revision != before or target.offset != from or end <= from) return;
    for (doc.text()[from..end]) |ch| if (!continuesCompletion(doc.index.lang, ch)) return;
    var n: usize = 0;
    for (self.choices[0..self.choice_count]) |candidate| {
        if (candidate.from > from or candidate.to < from or !candidate.matches(app.layer.ws.matching, doc.text()[candidate.from..end])) continue;
        self.choices[n] = candidate;
        self.choices[n].to += end - from;
        n += 1;
    }
    self.choice_count = n;
    if (n == 0) {
        self.trigger = .{ .uid = doc.uid, .revision = doc.revision, .offset = end };
        return;
    }
    self.choice_target.revision = doc.revision;
    self.choice_target.offset = end;
    app.overlay.choices = self.choices[0..n];
    popup(app, .completion);
}

pub fn accept(self: *Language, doc: *Doc, index: usize) !void {
    const selection = self.selection orelse return;
    if (selection.data.answer != .completion or !self.manager.valid(doc, self.choice_target)) return error.StaleLanguageResult;
    const items = self.choices[0..self.choice_count];
    if (index >= items.len) return;
    const edit = items[index];
    try doc.replace(.{ .start = edit.from, .end = edit.to }, edit.insert, if (edit.selection) |sel| .{
        .anchor = edit.from + sel.start,
        .pos = edit.from + sel.end,
    } else null);
    doc.reveal = true;
}

pub fn navigate(app: *App, loc: wire.Location) !void {
    // Never dispatch a URI, command, UNC location or a server-provided edit to
    // the shell. Only open validated regular text files on a local drive.
    const local = try std.mem.replaceOwned(u8, app.allocator, loc.path, "\\", "/");
    defer app.allocator.free(local);
    paths.validateRoot(local, true) catch return error.InvalidLanguageLocation;
    std.mem.replaceScalar(u8, local, '/', '\\');
    if (app.layer.ws.findTab(local) == null) {
        const stat = try std.Io.Dir.cwd().statFile(app.process.io, local, .{});
        if (stat.kind != .file) return error.InvalidLanguageLocation;
    }
    try app.openFileAt(local, .{ .definition = loc.position });
    app.layer.ws.revealFile();
    app.desk.invalidate();
}

pub fn hit(app: *App, i: usize) !void {
    const answer = (app.layer.language.selection orelse return).data.answer;
    const hits = switch (answer) {
        .symbols => |v| v,
        .references => |v| v,
        else => return,
    };
    if (i < hits.len) try navigate(app, .{ .path = hits[i].path, .position = hits[i].position });
}

fn popup(app: *App, comptime mode: @import("../overlay.zig").Mode) void {
    const layer = app.layer;
    app.openOverlay(mode, layer.view.popupOrigin(layer.ws.doc()));
    const dock = &layer.frame.dock;
    if (dock.find(.doc(layer.ws.active))) |id| app.overlay.owner = if (dock.nodes[id].floating != null) id else null;
}

fn symbolQuery(app: *App) []const u8 {
    const o = &app.overlay;
    if (o.mode == .search) return if (o.scope == .symbols or o.scope == .all) o.value() else "";
    const panel = &app.layer.search_panel;
    if (o.mode != .none or !panel.focused or !panel.needs_symbols or !app.layer.frame.dock.isActive(.search_panel)) return "";
    return if (panel.scope == .symbols or panel.scope == .all) panel.box.value() else "";
}

fn handle(app: *App, layer: *Layer, slot: *Manager.Slot, item: *Session.Result, visible: bool, now: u64) !void {
    var retained = false;
    defer if (!retained) item.destroy();
    const self = &layer.language;
    const manager = &self.manager;
    const ws = &layer.ws;
    const answer = item.data.answer;
    const target = item.data.target;
    if (visible and app.overlay.mode == .rename_wait and target.ticket == app.overlay.rename_ticket and (answer == .rename or answer == .failure))
        return @import("rename.zig").receive(app, target, answer);
    if (answer == .rename) return;
    if (answer == .refresh_semantic) return manager.refreshSemantic(slot, now);
    if (answer == .semantic) {
        if (manager.applySemantic(slot, ws, item)) {
            layer.preview_theme = null;
            if (visible) app.desk.invalidate();
        }
        return;
    }
    if (answer == .evaluation) {
        if (target.ticket != self.eval_serial) return;
        self.eval_until = now + 20;
        const i = ws.findUid(target.uid) orelse return;
        const doc = &ws.tabs.items[i];
        if (doc.revision != target.revision or (manager.forDoc(ws, doc) orelse return).session != slot.session) return;
        try doc.zig_preview.store(doc, target.offset, answer.evaluation, now);
        if (visible and doc.zig_preview.dirty) app.desk.invalidate();
        return;
    }
    if (answer == .inspection) {
        if (!visible or app.overlay.mode != .none) return;
        const i = ws.findUid(target.uid) orelse return;
        const doc = &ws.tabs.items[i];
        if (doc.revision != target.revision or (manager.forDoc(ws, doc) orelse return).session != slot.session) return;
        if (self.hover.receive(target, answer.inspection)) app.desk.invalidate();
        return;
    }
    if (try layer.formatting.receive(app, layer, target, answer)) return;
    if (answer == .formatting) return; // Response to a cancelled operation.
    const server = slot.session.opts.server.label();
    switch (answer) {
        .ready => |details| {
            slot.state = .ready;
            slot.inlay = details.inlay;
            slot.signatures = details.signatures;
            slot.semantic = details.semantic;
            std.log.debug("[LSP] {s}  {s}", .{ server, details.database orelse slot.session.opts.root });
            if (visible) app.desk.invalidate();
            return;
        },
        .refresh_hints => return manager.resetHints(slot),
        .refresh_diagnostics => {
            if (visible) try manager.refreshDiagnostics(ws, slot);
            return;
        },
        .hints => |items| {
            if (!app.editor_options.hints().enabled()) return;
            const update = manager.takeHints(slot, ws, target, items, now) orelse return;
            if (try layer.view.applyHints(update.doc, update.page, update.items)) {
                layer.preview_theme = null;
                if (visible) app.desk.invalidate();
            }
            return;
        },
        .diagnostics => |list| {
            const i = ws.findUid(target.uid) orelse return;
            const doc = &ws.tabs.items[i];
            const current = manager.forDoc(ws, doc) orelse return;
            if (current.session != slot.session) return;
            if (try Manager.applyDiagnostics(doc, target, list) and visible and ws.active == i) app.desk.invalidate();
            return;
        },
        .failure => |err| if (target.ticket == 0) {
            slot.state = .failed;
            if (visible and app.overlay.mode == .rename_wait and manager.forDoc(ws, ws.doc()) == slot) app.overlay.close();
            if (visible) app.tell(true, "{s} 启动或运行失败 · {s}", .{ server, @errorName(err) }) else app.backgroundError(layer, err);
            return;
        },
        else => {},
    }
    if (manager.ticket == target.ticket) manager.completing = null;
    if (!visible or !manager.valid(ws.doc(), target)) return;
    const o = &app.overlay;
    if (answer == .symbols) {
        if (self.search_len == 0 or !std.mem.eql(u8, symbolQuery(app), self.search[0..self.search_len]) or self.search_after != null) return;
    } else if (o.mode != .none) return;
    switch (answer) {
        .failure => |err| {
            if (manager.automatic) return;
            switch (err) {
                error.NoDefinition => {
                    if (!target.related) {
                        if (ZigC.startFallback(app.allocator, ws, &app.language_settings.values, app.process.environ_map) catch null) |task| {
                            if (self.native) |old| old.task.destroy();
                            self.native = .{ .task = task, .target = target };
                            return;
                        }
                    }
                    app.tell(false, "没有找到定义", .{});
                },
                error.NoHover => app.tell(false, "没有可用的类型信息", .{}),
                else => app.tell(true, "{s} 查询失败 · {s}", .{ server, @errorName(err) }),
            }
            return;
        },
        .definition => |loc| return navigate(app, loc),
        .completion => |choices| {
            if (choices.len == 0) {
                if (!manager.automatic) app.tell(false, "没有匹配的补全项", .{});
                return;
            }
            self.choice_count = @min(choices.len, self.choices.len);
            self.choice_target = target;
            @memcpy(self.choices[0..self.choice_count], choices[0..self.choice_count]);
            o.choices = self.choices[0..self.choice_count];
            popup(app, .completion);
        },
        .hover => |value| {
            popup(app, .language_info);
            o.info.local(ws.doc(), ws.doc().word(target.offset));
            o.info.server(value);
            app.desk.invalidate();
            return;
        },
        .references => |hits| {
            if (target.related) return showRelated(app, target, hits);
            if (hits.len == 0) return app.tell(false, "没有找到引用", .{});
            o.related = false;
            o.language_hits = hits;
            popup(app, .references);
        },
        .symbols => |hits| {
            const a = item.alloc();
            var visible_hits: std.ArrayList(Client.Hit) = .empty;
            for (hits) |match| {
                const file = try std.mem.replaceOwned(u8, a, match.path, "/", "\\");
                if (ws.folders.owner(file) == null) continue;
                var result = match;
                result.path = file;
                try visible_hits.append(a, result);
            }
            if (o.mode != .search) {
                try layer.search_panel.symbols(app, visible_hits.items);
                app.desk.invalidate();
                return;
            }
            o.language_query = try a.dupe(u8, o.value());
            // An action stores an index that survives closing the overlay.
            // Keep it relative to the filtered, workspace-local hit list.
            item.data.answer.symbols = visible_hits.items;
            o.language_hits = visible_hits.items;
            const selected = o.current();
            const moved = o.selected != 0;
            o.filter(ws);
            if (selected) |previous| if (previous != .language_hit and moved) {
                for (o.results[0..o.count], 0..) |choice, i| if (choice.same(previous)) {
                    o.selected = i;
                    break;
                };
            };
        },
        else => unreachable,
    }
    if (self.selection) |old| old.destroy();
    self.selection = item;
    retained = true;
    app.desk.invalidate();
}

fn inspect(app: *App, layer: *Layer, now: u64, visible: bool) void {
    const ws = &layer.ws;
    const self = &layer.language;
    const hover = &self.hover;
    if (!hover.armed) return;
    if (!visible or app.overlay.mode != .none) return hover.dismiss(&self.manager);
    const due = hover.due orelse return;
    if (now < due) return;
    hover.due = null;
    const target = hover.target() orelse return;
    const i = ws.findUid(target.uid) orelse return hover.dismiss(&self.manager);
    const doc = &ws.tabs.items[i];
    if (doc.revision != target.revision or !layer.frame.dock.isActive(.doc(i)) or !doc.wrapping.valid(doc)) return hover.dismiss(&self.manager);
    hover.preview.local(doc, hover.symbol.?.range);
    if (hover.preview.len != 0) app.desk.invalidate();
    hover.pending = self.manager.inspect(ws, doc, app.process.environ_map, layer.ordinal, target) catch false;
}

pub fn related(app: *App, row: usize) !void {
    const layer = app.layer;
    const ws = &layer.ws;
    const doc = ws.doc();
    if (ws.remote() != null or doc.untitled) return;
    try doc.index.update(doc);
    const mark = doc.index.definitions.at(row) orelse return;
    const self = &layer.language;
    self.cancel();
    if (self.relation) |old| {
        if (old.task) |task| task.destroy();
        self.relation = null;
    }
    doc.move(mark.offset, false);
    self.relation = .{
        .target = .{ .uid = doc.uid, .revision = doc.revision, .offset = mark.offset, .ticket = self.manager.ticket, .related = true },
        .task = if (mark.isType()) null else try Related.start(app.allocator, ws, mark),
        .fallback = if (mark.isType() or mark.virtual) .implementation else if (mark.kind == .body) .declaration else .counterpart,
        .notify_after = app.time() + 0.6,
    };
    app.desk.invalidate();
}

/// Always detach picker data from the source worker or graph. Closing the
/// popup clears its rows before the selected action is actually dispatched.
fn showRelated(app: *App, target: Client.Target, hits: []const Client.Hit) !void {
    const ws = &app.layer.ws;
    const doc = ws.doc();
    const item = try Session.Result.init(app.allocator);
    var retained = false;
    defer if (!retained) item.destroy();
    const a = item.alloc();
    var list: std.ArrayList(Client.Hit) = .empty;
    const origin = try wire.position(doc.text(), target.offset);
    for (hits) |match| {
        if (match.position.line == origin.line and match.position.character == origin.character and ws.folders.equal(doc.path, match.path)) continue;
        var copy = match;
        copy.name = try a.dupe(u8, match.name);
        copy.path = try a.dupe(u8, match.path);
        try list.append(a, copy);
    }
    if (list.items.len == 0) return app.tell(false, "没有找到相关定义", .{});
    if (list.items.len == 1) return navigate(app, .{ .path = list.items[0].path, .position = list.items[0].position });
    Related.sort(list.items);
    item.data = .{ .target = target, .answer = .{ .references = list.items } };
    const self = &app.layer.language;
    if (self.selection) |old| old.destroy();
    self.selection = item;
    retained = true;
    app.overlay.related = true;
    app.overlay.language_hits = list.items;
    popup(app, .references);
    app.desk.invalidate();
}

fn pollRelated(app: *App, layer: *Layer, visible: bool) !void {
    const self = &layer.language;
    const job = self.relation orelse return;
    const ws = &layer.ws;
    const doc = ws.doc();
    const valid = visible and app.overlay.mode == .none and self.manager.valid(doc, job.target);
    if (valid) if (job.notify_after) |time| {
        if (app.time() >= time) {
            self.relation.?.notify_after = null;
            app.tell(false, "正在查找相关定义…", .{});
        }
    };
    if (job.task) |task| {
        if (!valid) task.cancel();
        if (!task.ready()) return;
        self.relation = null;
        defer task.destroy();
        try task.finish();
        if (!valid or task.stop.load(.acquire)) return;
        if (task.job.hits.items.len != 0) return showRelated(app, job.target, task.job.hits.items);
    } else {
        if (!valid) {
            self.relation = null;
            return;
        }
        const cache = &layer.visuals.classes;
        try cache.updateSelection(app.allocator, ws, doc, std.hash.Wyhash.hash(doc.uid, doc.path));
        cache.requestIndex(app.allocator, ws, doc);
        if (cache.pending()) return;
        self.relation = null;
        if (cache.current) |id| {
            var arena = std.heap.ArenaAllocator.init(app.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const types = try cache.directory.?.related(a, id);
            if (types.len != 0) {
                const hits = try a.alloc(Client.Hit, types.len);
                for (types, hits) |ty, *dest| dest.* = .{
                    .path = ty.path,
                    .name = ty.display orelse ty.name,
                    .position = .{ .line = ty.row, .character = ty.utf16_column },
                    .kind = if (ty.kind == .interface) 11 else 5,
                };
                return showRelated(app, job.target, hits);
            }
        }
    }
    if (Manager.serviceFor(ws, doc) == null) return app.tell(false, "没有找到相关定义", .{});
    try requestServer(app, job.fallback);
}

fn pollNative(app: *App, layer: *Layer, visible: bool) !void {
    const self = &layer.language;
    const job = self.native orelse return;
    const valid = visible and app.overlay.mode == .none and self.manager.valid(layer.ws.doc(), job.target);
    if (!valid) job.task.cancel();
    if (!job.task.ready()) return;
    self.native = null;
    defer job.task.destroy();
    job.task.finish() catch {
        job.task.job.result = null;
    };
    if (!valid or job.task.stop.load(.acquire)) return;
    if (job.task.job.result) |loc| return navigate(app, loc);
    if (job.task.job.fallback != null) return app.tell(false, "没有找到定义", .{});
    try requestServer(app, .definition);
}

fn visibleRows(layer: *Layer, i: usize, doc: *Doc) ?struct { first: usize, last: usize } {
    const body = layer.frame.body(.doc(i));
    if (body.empty() or !doc.wrapping.valid(doc)) return null;
    const line_height = @max(1, layer.view.line_height);
    const end = doc.visibleLines() - 1;
    const first = @min(end, ui.index(doc.scroll_y / line_height) -| 1);
    const last = @min(end, first + ui.index(body.height / line_height) + 3);
    return .{ .first = doc.wrapping.line(doc, first).row, .last = doc.wrapping.line(doc, last).row };
}

pub fn poll(app: *App, layer: *Layer, now: u64) !void {
    const ws = &layer.ws;
    const self = &layer.language;
    const manager = &self.manager;
    manager.settings = &app.language_settings;
    const visible = layer == app.layer and !app.deck.open;
    try pollNative(app, layer, visible);
    try pollRelated(app, layer, visible);
    inspect(app, layer, now, visible);
    if (ws.remote()) |remote| {
        if (visible and remote.highlight != null and ws.active < ws.tabs.items.len) {
            const rows = visibleRows(layer, ws.active, ws.doc()) orelse return;
            try remote.highlightVisible(ws.doc(), rows.first, rows.last, now);
        }
        return;
    }
    try manager.tick(ws, app.process.environ_map, layer.ordinal, now, visible);
    for (manager.slots.items) |*slot| {
        const pct = slot.session.progress.percent.load(.acquire);
        if (slot.last_progress != pct) {
            slot.last_progress = pct;
            if (visible) app.desk.invalidate();
        }
        for (0..24) |_| {
            const item = slot.session.poll() orelse break;
            if (slot.state == .stopping) {
                item.destroy();
                continue;
            }
            try handle(app, layer, slot, item, visible, now);
        }
    }
    if (!visible) return;
    if (app.overlay.mode == .rename_wait and
        (app.overlay.rename_ticket != manager.ticket or app.time() - app.overlay.opened > 125))
    {
        app.overlay.close();
        app.tell(false, "重命名请求已取消", .{});
    }
    const features = app.editor_options.hints();
    for (ws.tabs.items, 0..) |*doc, i| {
        const rows = visibleRows(layer, i, doc) orelse continue;
        try manager.requestVisible(ws, doc, app.process.environ_map, layer.ordinal, rows.first, rows.last, now, features);
        if (now < self.eval_until or !app.editor_options.zig_notes or doc.index.lang != .zig) continue;
        const slot = manager.forDoc(ws, doc) orelse continue;
        if (slot.state != .ready or slot.session.opts.server != .zig_analyzer) continue;
        const offset = doc.zig_preview.next(doc, rows.first, rows.last, now) orelse continue;
        self.eval_serial +%= 1;
        self.eval_until = now + 3000;
        slot.session.submit(.{ .evaluate = .{ .uid = doc.uid, .revision = doc.revision, .offset = offset, .ticket = self.eval_serial } }) catch {};
    }
    if (now >= self.eval_until) self.eval_until = now + 120;
    const o = &app.overlay;
    if (self.trigger) |target| if (now >= self.trigger_at) {
        self.trigger = null;
        const doc = ws.doc();
        if (o.mode == .none and doc.uid == target.uid and doc.revision == target.revision and doc.caret.pos == target.offset and doc.index.lang.usesServer()) {
            manager.request(ws, app.process.environ_map, layer.ordinal, .completion, "", true) catch {};
        }
    };
    const query = symbolQuery(app);
    if (query.len < 2 or query.len > self.search.len or manager.forDoc(ws, ws.doc()) == null) {
        self.search_len = 0;
        self.search_after = null;
        return;
    }
    if (!std.mem.eql(u8, query, self.search[0..self.search_len])) {
        @memcpy(self.search[0..query.len], query);
        self.search_len = query.len;
        self.search_after = now + 70;
    }
    if (self.search_after) |due| if (now >= due) {
        self.search_after = null;
        manager.request(ws, app.process.environ_map, layer.ordinal, .symbols, query, true) catch {};
    };
}
