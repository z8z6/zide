//! Local language sessions belong to a workspace, never to an individual
//! viewport. Each open buffer has one identity, even in split/floating views.
const std = @import("std");
const Session = @import("session.zig");
const Client = Session.Client;
const Workspace = @import("../editor/workspace.zig");
const Doc = @import("../editor/document.zig");
const wire = @import("protocol.zig");
const columns = @import("zide_ui").columns;
const registry = @import("../languages/registry.zig");
const Language = registry.Language;
const Server = registry.Server;
const Allocator = std.mem.Allocator;
const Memory = @import("zide_ui").Memory;
const Manager = @This();
const Inlay = @import("inlay.zig");
const HintView = @import("hint_view.zig");
const SemanticView = @import("semantic_view.zig");

test {
    _ = @import("rename.zig");
    _ = @import("../editor/rename.zig");
    _ = @import("project.zig");
    _ = @import("navigation.zig");
    _ = @import("document_servers.zig");
    _ = @import("local_completions.zig");
}

pub const State = enum { starting, ready, failed, stopping };
pub const Slot = struct {
    session: *Session,
    state: State = .starting,
    last_progress: i16 = -1,
    inlay: bool = false,
    signatures: bool = false,
    semantic: @import("semantic_tokens.zig").Modes = .{},
    background: ?Client.Target = null,
    started: u64 = 0,
};
const Binding = struct {
    uid: u64,
    path: []const u8,
    session: *Session,
    revision: u64,
    saved: u64,
    changed_at: ?u64 = null,
    pending_revision: u64 = 0,
    hints: HintView = .{},
    semantic: SemanticView = .{},
};
settings: ?*const @import("settings.zig") = null,
storage: ?*const @import("../storage/paths.zig") = null,
slots: std.ArrayList(Slot) = .empty,
bindings: std.ArrayList(Binding) = .empty,
ticket: u64 = 0,
hint_ticket: u64 = 0,
semantic_ticket: u64 = 0,
completing: ?Client.Target = null,
automatic: bool = false,

pub fn deinit(self: *Manager, parent: Allocator) void {
    const a = Memory.select(parent, .background);
    for (self.slots.items) |slot| slot.session.shutdown();
    for (self.slots.items) |slot| slot.session.destroy();
    self.slots.deinit(a);
    for (self.bindings.items) |binding| a.free(binding.path);
    self.bindings.deinit(a);
    self.* = .{};
}

pub fn serviceFor(ws: *Workspace, doc: *const Doc) ?Server {
    if (!doc.isText() or ws.remote() != null or doc.untitled or ws.folders.paths.len == 0) return null;
    // A regular file on a local drive can be opened by an earlier definition
    // request. Its location does not have to be inside the project tree.
    if (ws.folders.owner(doc.path) == null and
        !(doc.path.len >= 3 and std.ascii.isAlphabetic(doc.path[0]) and doc.path[1] == ':' and std.fs.path.isSep(doc.path[2]))) return null;
    return Language.detect(doc.path).server();
}

fn findSlot(self: *Manager, ws: *Workspace, root: []const u8, service: Server) ?*Slot {
    for (self.slots.items) |*slot| {
        if (slot.session.opts.server == service and ws.folders.equal(root, slot.session.opts.root)) return slot;
    }
    return null;
}

fn analysisRoot(ws: *Workspace, doc: *const Doc) []const u8 {
    const len = doc.analysis_root_len orelse 0;
    return if (len == 0) ws.languageRoot(doc) else doc.path[0..len];
}

pub fn forDoc(self: *Manager, ws: *Workspace, doc: *const Doc) ?*Slot {
    const service = serviceFor(ws, doc) orelse return null;
    const slot = self.findSlot(ws, analysisRoot(ws, doc), service) orelse return null;
    return if (slot.state == .stopping) null else slot;
}

fn startSlot(self: *Manager, ws: *Workspace, workspace: []const u8, root: []const u8, service: Server, env: *const std.process.Environ.Map, ordinal: usize) !*Slot {
    try self.slots.ensureUnusedCapacity(Memory.select(ws.allocator, .background), 1);
    var tmp = std.heap.ArenaAllocator.init(Memory.select(ws.allocator, .scratch));
    defer tmp.deinit();
    const a = tmp.allocator();
    // Eclipse forbids nesting its workspace under a source tree. Its lock is
    // exclusive, including across layers with different unsaved buffers.
    const base = if (self.storage) |storage| storage.dir(.cache) else null;
    const cache = if (service == .jdtls and base != null)
        try std.fmt.allocPrint(a, "{s}\\lsp\\{x}-{x}-{d}", .{ base.?, std.hash.Wyhash.hash(0, root), std.hash.Wyhash.hash(0, ws.folders.key), ordinal })
    else if (!ws.folders.equal(root, workspace))
        try std.fs.path.join(a, &.{ ws.cacheFor(workspace) orelse try std.fs.path.join(a, &.{ workspace, ".zide", "cache", "lsp" }), try std.fmt.allocPrint(a, "{x}", .{std.hash.Wyhash.hash(0, root)}) })
    else
        ws.cacheFor(root);
    const session = try Session.start(ws.allocator, ws.io, .{ .root = root, .workspace = workspace, .server = service, .inherited = env, .cache = cache, .paths = if (self.settings) |settings| settings.values else .{} });
    self.slots.appendAssumeCapacity(.{ .session = session });
    return &self.slots.items[self.slots.items.len - 1];
}

fn post(session: *Session, doc: *const Doc, reason: enum { sync, save, recheck }) !void {
    try session.submit(.{ .update = .{
        .uid = doc.uid,
        .revision = doc.revision,
        .path = doc.path,
        .text = doc.text(),
        .saved = reason == .save,
        .recheck = reason == .recheck,
    } });
}

/// A server may request a refresh for its workspace. Only refresh the
/// displayed file, and only through the session that owns it.
pub fn refreshDiagnostics(self: *Manager, ws: *Workspace, source: ?*Slot) !void {
    const doc = ws.doc();
    // A manual refresh must pick up newly configured build directories and
    // external changes to the compilation database mirrored at startup.
    if (source == null and serviceFor(ws, doc) == .clangd) {
        self.restart(ws);
        doc.analysis_root_len = null;
        return;
    }
    const slot = self.forDoc(ws, doc) orelse return;
    if (slot.state != .ready or (source != null and slot != source.?)) return;
    for (self.bindings.items) |binding| {
        if (binding.uid != doc.uid or binding.session != slot.session or !ws.folders.equal(binding.path, doc.path)) continue;
        // An unsent edit already schedules diagnostics with its next update.
        if (binding.revision == doc.revision) try post(slot.session, doc, if (source == null) .recheck else .sync);
        return;
    }
}

fn flush(binding: *Binding, doc: *const Doc, now: u64, force: bool) !void {
    if (binding.revision == doc.revision and binding.saved == doc.saved_revision) {
        binding.changed_at = null;
        return;
    }
    const saved = doc.saved_revision != binding.saved;
    if (!force and !saved) {
        if (binding.changed_at == null or binding.pending_revision != doc.revision) {
            binding.pending_revision = doc.revision;
            binding.changed_at = now;
        }
        if (now -| binding.changed_at.? < 70) return;
    }
    try post(binding.session, doc, if (saved) .save else .sync);
    binding.revision = doc.revision;
    binding.saved = doc.saved_revision;
    binding.changed_at = null;
}

fn ensure(self: *Manager, ws: *Workspace, doc: *Doc, env: *const std.process.Environ.Map, ordinal: usize, now: u64, force: bool) !?*Session {
    const service = serviceFor(ws, doc) orelse return null;
    const workspace = ws.languageRoot(doc);
    if (doc.analysis_root_len == null) {
        const project = @import("project.zig").resolve(ws.io, workspace, doc.path, service);
        doc.analysis_root_len = if (ws.folders.equal(project, workspace)) 0 else project.len;
    }
    const root = analysisRoot(ws, doc);
    const slot = self.findSlot(ws, root, service) orelse try self.startSlot(ws, workspace, root, service, env, ordinal);
    if (slot.state == .stopping or slot.state == .failed or slot.session.done.isSet()) return null;
    for (self.bindings.items) |*binding| if (binding.uid == doc.uid and binding.session == slot.session and ws.folders.equal(binding.path, doc.path)) {
        try flush(binding, doc, now, force);
        return slot.session;
    };
    const a = Memory.select(ws.allocator, .background);
    try self.bindings.ensureUnusedCapacity(a, 1);
    const copy = try a.dupe(u8, doc.path);
    errdefer a.free(copy);
    try post(slot.session, doc, .sync);
    self.bindings.appendAssumeCapacity(.{ .uid = doc.uid, .path = copy, .session = slot.session, .revision = doc.revision, .saved = doc.saved_revision });
    return slot.session;
}

pub fn tick(self: *Manager, ws: *Workspace, env: *const std.process.Environ.Map, ordinal: usize, now: u64, visible: bool) !void {
    if (ws.remote() != null) return;
    var i: usize = 0;
    while (i < self.bindings.items.len) {
        const binding = &self.bindings.items[i];
        const s = binding.session;
        if (ws.findUid(binding.uid)) |tab| {
            const doc = &ws.tabs.items[tab];
            if (!s.stop.isSet() and !s.done.isSet() and doc.isText() and !doc.untitled and ws.folders.equal(binding.path, doc.path) and ws.folders.equal(s.opts.root, analysisRoot(ws, doc))) {
                try flush(binding, doc, now, false);
                i += 1;
                continue;
            }
            clearSemantic(doc);
        }
        if (!s.stop.isSet() and !s.done.isSet()) s.submit(.{ .close = binding.uid }) catch {};
        Memory.select(ws.allocator, .background).free(self.bindings.swapRemove(i).path);
    }
    i = 0;
    while (i < self.slots.items.len) {
        const slot = &self.slots.items[i];
        if (ws.folders.index(slot.session.opts.workspace orelse slot.session.opts.root) == null) {
            slot.state = .stopping;
            slot.session.shutdown();
        }
        if (slot.state == .stopping and slot.session.done.isSet()) {
            self.slots.swapRemove(i).session.destroy();
            continue;
        }
        i += 1;
    }
    if (visible) _ = try self.ensure(ws, ws.doc(), env, ordinal, now, false);
}

pub fn request(self: *Manager, ws: *Workspace, env: *const std.process.Environ.Map, ordinal: usize, kind: Client.Action, query: []const u8, automatic: bool) !void {
    return self.submitRequest(ws, env, ordinal, kind, query, automatic, .{});
}

pub fn submitRequest(self: *Manager, ws: *Workspace, env: *const std.process.Environ.Map, ordinal: usize, kind: Client.Action, query: []const u8, automatic: bool, formatting: @import("../format/edits.zig").Options) !void {
    const s = try self.ensure(ws, ws.doc(), env, ordinal, 0, true) orelse return error.LanguageUnavailable;
    if (kind == .rename) {
        for (ws.tabs.items) |*tab| {
            if (tab == ws.doc() or !tab.dirty() or !tab.isText() or tab.untitled) continue;
            if (serviceFor(ws, tab) != s.opts.server or !ws.folders.equal(ws.languageRoot(tab), ws.languageRoot(ws.doc()))) continue;
            _ = try self.ensure(ws, tab, env, ordinal, 0, true);
        }
    }
    const doc = ws.doc();
    self.ticket += 1;
    self.automatic = automatic;
    const target = Client.Target{
        .uid = doc.uid,
        .revision = doc.revision,
        .offset = doc.caret.pos,
        .ticket = self.ticket,
        .related = kind == .counterpart or kind == .declaration or kind == .implementation,
    };
    self.completing = null;
    try s.submit(.{ .request = .{ .action = kind, .query = query, .target = target, .formatting = formatting, .matching = ws.matching } });
    if (kind == .completion) self.completing = target;
}
pub fn inspect(self: *Manager, ws: *Workspace, doc: *Doc, env: *const std.process.Environ.Map, ordinal: usize, target: Client.Target) !bool {
    const session = try self.ensure(ws, doc, env, ordinal, 0, true) orelse return false;
    try session.submit(.{ .inspect = target });
    return true;
}

pub fn cancelInspection(self: *Manager, uid: u64) void {
    for (self.bindings.items) |binding| {
        if (binding.uid == uid and !binding.session.stop.isSet()) binding.session.submit(.cancel_inspect) catch {};
    }
}

pub fn cancel(self: *Manager) void {
    self.completing = null;
    self.ticket += 1;
    for (self.slots.items) |slot| if (slot.state == .ready or slot.state == .starting) slot.session.submit(.cancel) catch {};
}

pub fn resetHints(self: *Manager, slot: *Slot) void {
    if (slot.background != null) slot.session.submit(.cancel_hints) catch {};
    slot.background = null;
    for (self.bindings.items) |*binding| {
        if (binding.session == slot.session) binding.hints = .{};
    }
}

pub fn clearHints(self: *Manager, ws: *Workspace) void {
    self.changeHints(ws, .{ .parameters = false, .types = false });
}

pub fn changeHints(self: *Manager, ws: *Workspace, features: Inlay.Features) void {
    for (self.slots.items) |*slot| self.resetHints(slot);
    for (ws.tabs.items) |*doc| doc.inlay_hints.retain(features);
}

fn clearSemantic(doc: *Doc) void {
    if (doc.semantic.revision == null) return;
    doc.semantic.clear();
    doc.wrapping.minimap.invalidate();
}

pub fn refreshSemantic(self: *Manager, slot: *Slot, now: u64) void {
    for (self.bindings.items) |*binding| {
        if (binding.session == slot.session) binding.semantic.refresh(now);
    }
}

pub fn applySemantic(self: *Manager, slot: *Slot, ws: *Workspace, msg: *Session.Result) bool {
    const target = msg.data.target;
    const doc = &ws.tabs.items[ws.findUid(target.uid) orelse return false];
    if (target.ticket == 0 or doc.revision != target.revision or (self.forDoc(ws, doc) orelse return false) != slot) return false;
    for (self.bindings.items) |*b| {
        if (b.uid != target.uid or b.session != slot.session or !ws.folders.equal(b.path, doc.path)) continue;
        if (b.semantic.ticket != target.ticket or b.revision != target.revision) return false;
        b.semantic.ticket = 0;
        return doc.applySemantic(&msg.arena, if (msg.data.answer.semantic) |reply| reply.spans else null, target.revision);
    }
    return false;
}

pub fn requestVisible(self: *Manager, ws: *Workspace, doc: *Doc, env: *const std.process.Environ.Map, ordinal: usize, first: usize, last: usize, now: u64, features: Inlay.Features) !void {
    if (doc.index.revision != doc.revision or !doc.index.lang.usesServer()) return;
    const session = try self.ensure(ws, doc, env, ordinal, now, false) orelse return;
    const slot = self.forDoc(ws, doc) orelse return;
    if (slot.state != .ready) return;
    const b = for (self.bindings.items) |*binding| {
        if (binding.uid == doc.uid and binding.session == session) break binding;
    } else return;
    if (b.semantic.needsRequest(doc, slot.semantic, first, last, now) and b.revision == doc.revision) {
        self.semantic_ticket += 1;
        const target = Client.Target{ .uid = doc.uid, .revision = doc.revision, .ticket = self.semantic_ticket };
        try session.submit(.{ .semantic = .{ .target = target, .range = b.semantic.range(doc) } });
        b.semantic.submitted(target.ticket);
    }
    if (!features.enabled() or !(slot.inlay or (features.parameters and slot.signatures and doc.index.lang == .python))) return;
    const window = &b.hints;
    const needed = window.needsRequest(doc, first, last, now);
    if (slot.background) |target| {
        // Only cancel the background request. Completed pages remain usable.
        const outdated = if (target.uid == doc.uid)
            target.ticket != window.ticket
        else if (ws.findUid(target.uid)) |i|
            ws.tabs.items[i].revision != target.revision
        else
            true;
        if (outdated or now -| slot.started > 8500) {
            try session.submit(.cancel_hints);
            _ = self.takeHints(slot, ws, target, null, now);
        } else return;
    }
    if (!needed or b.revision != doc.revision or self.completing != null) return;
    var spans: [32]Inlay.Range = undefined;
    const ranges = window.ranges(doc, &spans);
    var calls: [Inlay.Call.max_calls]Inlay.Call = undefined;
    self.hint_ticket +%= 1;
    const target = Client.Target{ .uid = doc.uid, .revision = doc.revision, .ticket = self.hint_ticket };
    try session.submit(.{ .hints = .{
        .target = target,
        .ranges = ranges,
        .features = features,
        .calls = if (slot.inlay) &.{} else @import("python_calls.zig").collect(&calls, doc, ranges),
    } });
    window.due = null;
    window.ticket = target.ticket;
    slot.background = target;
    slot.started = now;
}

const HintUpdate = struct { doc: *Doc, page: Inlay.Page, items: []const Inlay.Hint };

pub fn takeHints(self: *Manager, slot: *Slot, ws: *Workspace, target: Client.Target, reply: ?[]const Inlay.Hint, now: u64) ?HintUpdate {
    const pending = slot.background orelse return null;
    if (!std.meta.eql(pending, target)) return null;
    slot.background = null;
    const doc = &ws.tabs.items[ws.findUid(target.uid) orelse return null];
    if (doc.revision != target.revision or (self.forDoc(ws, doc) orelse return null).session != slot.session) return null;
    for (self.bindings.items) |*binding| {
        if (binding.session != slot.session or binding.uid != target.uid or !ws.folders.equal(binding.path, doc.path)) continue;
        const window = &binding.hints;
        if (window.ticket != target.ticket or window.revision != doc.revision or window.folds != doc.index.folds.generation) return null;
        const page = window.page orelse return null;
        const items = reply orelse {
            window.failed(now);
            return null;
        };
        if (window.retryReduction(doc, page, items, now)) return null;
        window.ticket = 0;
        window.page = null;
        return .{ .doc = doc, .page = page, .items = items };
    }
    return null;
}

pub fn reconfigure(self: *Manager, ws: *Workspace, server: ?Server) void {
    for (self.slots.items) |*slot| {
        if (server != null and slot.session.opts.server != server.?) continue;
        slot.state = .stopping;
        slot.session.shutdown();
    }
    for (ws.tabs.items) |*doc| {
        if (!doc.isText()) continue;
        const service = Language.detect(doc.path).server() orelse continue;
        if (server != null and service != server.?) continue;
        doc.analysis_root_len = null;
        clearSemantic(doc);
        doc.inlay_hints.clear();
        if (doc.index.diagnostics_ready) doc.index.invalidate();
    }
    if (serviceFor(ws, ws.doc())) |service| if (server == null or server.? == service) {
        self.ticket += 1;
        self.completing = null;
    };
}
pub fn restart(self: *Manager, ws: *Workspace) void {
    if (self.forDoc(ws, ws.doc())) |slot| {
        for (ws.tabs.items) |*doc| {
            if (self.forDoc(ws, doc) == slot) {
                doc.analysis_root_len = null;
                if (doc.index.diagnostics_ready) doc.index.invalidate();
                clearSemantic(doc);
                doc.inlay_hints.clear();
            }
        }
        slot.state = .stopping;
        slot.session.shutdown();
        self.ticket += 1;
        self.completing = null;
    }
}
pub fn valid(self: *const Manager, doc: *const Doc, target: Client.Target) bool {
    return self.ticket == target.ticket and target.uid == doc.uid and doc.revision == target.revision and doc.caret.pos == target.offset;
}

/// Convert UTF-16 columns on just the target line. Diagnostics are bounded,
/// owned by the document and replaced in one revision-checked operation.
pub fn applyDiagnostics(doc: *Doc, target: Client.Target, items: []const Client.Diagnostic) !bool {
    if (doc.uid != target.uid or doc.revision != target.revision) return false;
    try doc.index.prepare(doc);
    if (!doc.index.lang.usesServer()) return false;
    const list = &doc.index.issues;
    try list.ensureTotalCapacity(doc.allocator, items.len);
    const details = &doc.index.issue_details;
    var total: usize = 0;
    for (items) |item| total += item.message.len;
    try details.ensureTotalCapacity(doc.allocator, total);
    doc.index.clearIssues();
    for (items) |item| {
        if (item.start.line >= doc.lineCount()) continue;
        const line = doc.line(item.start.line);
        const from = wire.byteOffset(line, .{ .line = 0, .character = item.start.character }) catch continue;
        const to = if (item.end.line == item.start.line) wire.byteOffset(line, .{ .line = 0, .character = item.end.character }) catch from else line.len;
        const col = doc.tabs.width(line[0..from], 0);
        try doc.index.addIssue(.{ .row = item.start.line, .col = col, .width = std.math.clamp(doc.tabs.width(line[0..to], 0) -| col, 1, 128), .severity = switch (item.severity) {
            1 => .err,
            2 => .warning,
            else => .info,
        } }, item.message);
    }
    doc.index.diagnostics_ready = true;
    return true;
}

test "multibyte server locations become visual columns and stale diagnostics do not overwrite" {
    const t = std.testing;
    var doc = try Doc.init(t.allocator, "test.py", "😀中文 = 1\n");
    defer doc.deinit();
    doc.uid = 42;
    const items = [_]Client.Diagnostic{.{ .start = .{ .line = 0, .character = 4 }, .end = .{ .line = 0, .character = 5 }, .message = "wrong\nvalue", .severity = 2 }};
    try t.expect(try applyDiagnostics(&doc, .{ .uid = 42, .revision = 0 }, &items));
    try t.expectEqual(columns.width("😀中文", 0), doc.index.issues.items[0].col);
    try t.expectEqualStrings("wrong value", doc.index.issues.items[0].text());
    try t.expectEqualStrings("wrong\nvalue", doc.index.issueMessage(0));
    var long = items;
    const message = "首行\r\n" ++ ("一段可复制的长诊断，测试完整性。" ++ "包括建议和候选类型。\n") ++
        "the diagnostic must not end at the width of the panel. " ++
        "the diagnostic must not end at the width of the panel. " ++
        "the diagnostic must not end at the width of the panel. " ++ "消息末尾";
    long[0].message = message;
    try t.expect(try applyDiagnostics(&doc, .{ .uid = 42, .revision = 0 }, &long));
    try t.expect(doc.index.issues.items[0].text().len < message.len);
    try t.expect(std.mem.endsWith(u8, doc.index.issues.items[0].text(), "…"));
    try t.expect(std.unicode.utf8ValidateSlice(doc.index.issues.items[0].text()));
    try t.expectEqualStrings(message, doc.index.issueMessage(0));
    try t.expect(!try applyDiagnostics(&doc, .{ .uid = 42, .revision = 1 }, &.{}));
    try t.expectEqual(1, doc.index.issues.items.len);
    try t.expect(try applyDiagnostics(&doc, .{ .uid = 42, .revision = 0 }, &.{}));
    try t.expectEqual(0, doc.index.issues.items.len);
}

test "external definitions follow the originating folder across languages, repeated opens and root changes" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var paths = std.heap.ArenaAllocator.init(a);
    defer paths.deinit();
    const temp = paths.allocator();
    for ([_][]const u8{ "one", "two", "sdk" }) |folder| {
        try tmp.dir.createDirPath(t.io, folder);
        try tmp.dir.writeFile(t.io, .{ .sub_path = try std.fs.path.join(temp, &.{ folder, "build.zig" }), .data = "const n = 42;" });
    }
    try tmp.dir.writeFile(t.io, .{ .sub_path = "sdk/win.h", .data = "typedef int Number;" });
    const one = try tmp.dir.realPathFileAlloc(t.io, "one", temp);
    const two = try tmp.dir.realPathFileAlloc(t.io, "two", temp);
    const sdk = try tmp.dir.realPathFileAlloc(t.io, "sdk", temp);
    const zig = try tmp.dir.realPathFileAlloc(t.io, "sdk/build.zig", temp);
    const header = try tmp.dir.realPathFileAlloc(t.io, "sdk/win.h", temp);
    var ws = try Workspace.fromPaths(a, t.io, &.{ one, two });
    defer ws.deinit();
    try ws.open(try tmp.dir.realPathFileAlloc(t.io, "one/build.zig", temp));
    try ws.open(try tmp.dir.realPathFileAlloc(t.io, "two/build.zig", temp));
    const loc = Workspace.Remote.Location{ .definition = .{ .line = 0, .character = 0 } };
    try t.expect(try ws.openAt(zig, loc));
    try t.expectEqual(.zig_analyzer, serviceFor(&ws, ws.doc()).?);
    try t.expectEqualStrings(two, ws.languageRoot(ws.doc()));
    try t.expect(try ws.openAt(header, loc));
    try t.expectEqual(.clangd, serviceFor(&ws, ws.doc()).?);
    try t.expectEqualStrings(two, ws.languageRoot(ws.doc()));
    try t.expect(ws.folders.owner(header) == null);
    try t.expect(ws.findEntry(zig) == null);
    ws.activate(0);
    try t.expect(try ws.openAt(header, loc));
    try t.expectEqualStrings(one, ws.languageRoot(ws.doc()));
    try t.expectEqual(4, ws.tabs.items.len);
    try ws.removeFolder(0);
    try t.expectEqualStrings(two, ws.languageRoot(ws.doc()));
    ws.activate(ws.findTab(zig).?);
    try t.expectEqualStrings(two, ws.languageRoot(ws.doc()));
    try tmp.dir.access(t.io, "sdk/build.zig", .{});
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "sdk/.zide", .{}));
    try ws.addFolders(&.{sdk});
    try t.expectEqualStrings(sdk, ws.languageRoot(ws.doc()));
    try ws.newDraft(.zig);
    try t.expect(serviceFor(&ws, ws.doc()) == null);
}

test "stale semantic and hint replies cannot repaint after scrolling, typing, refresh or changing session" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "one.c", .data = "int value;" });
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(root);
    var ws = try Workspace.fromProject(a, t.io, root, "one.c");
    defer ws.deinit();
    const doc = ws.doc();
    var session = Session{ .a = a, .io = t.io, .opts = .{ .root = root, .server = .clangd, .inherited = undefined }, .arena = .{} };
    var manager = Manager{};
    defer manager.slots.deinit(a);
    defer manager.bindings.deinit(a);
    try manager.slots.append(a, .{ .session = &session, .state = .ready });
    const slot = &manager.slots.items[0];
    try manager.bindings.append(a, .{
        .uid = doc.uid,
        .session = &session,
        .revision = doc.revision,
        .saved = doc.revision,
        .path = doc.path,
        .semantic = .{ .ticket = 45, .revision = doc.revision },
    });
    const result = try Session.Result.init(a);
    defer result.destroy();
    const spans = try result.alloc().dupe(@import("semantic_tokens.zig").Span, &.{.{ .start = 4, .end = 9, .role = .variable }});
    result.data = .{
        .target = .{ .uid = doc.uid, .revision = doc.revision, .ticket = 45 },
        .answer = .{ .semantic = .{ .method = .full, .spans = spans, .patched = false } },
    };
    var unrelated = slot.*;
    try t.expect(!manager.applySemantic(&unrelated, &ws, result));
    const hints = &manager.bindings.items[0].hints;
    const old = Client.Target{ .uid = doc.uid, .revision = doc.revision, .ticket = 1 };
    const current = Client.Target{ .uid = doc.uid, .revision = doc.revision, .ticket = 2 };
    hints.* = .{ .ticket = current.ticket, .revision = doc.revision, .page = .at(0, false), .folds = doc.index.folds.generation };
    slot.background = current;
    try t.expect(manager.takeHints(slot, &ws, old, &.{}, 10) == null);
    try t.expectEqual(current.ticket, slot.background.?.ticket);
    try t.expect(manager.takeHints(slot, &ws, current, null, 12) == null);
    try t.expect(hints.due != null and slot.background == null);
    hints.ticket = 3;
    hints.due = null;
    const retry = Client.Target{ .uid = doc.uid, .revision = doc.revision, .ticket = 3 };
    slot.background = retry;
    try doc.insert(" ");
    try t.expect(manager.takeHints(slot, &ws, retry, &.{}, 300) == null);
    try t.expect(slot.background == null);
    try t.expect(!manager.applySemantic(slot, &ws, result));
    try doc.undo(false);
    manager.refreshSemantic(slot, 33);
    try t.expect(!manager.applySemantic(slot, &ws, result));
    manager.bindings.items[0].semantic.submitted(46);
    try t.expect(!manager.applySemantic(slot, &ws, result));
    result.data.target.ticket = 46;
    doc.wrapping.minimap.width = 92;
    try t.expect(manager.applySemantic(slot, &ws, result));
    try t.expectEqual(0, doc.wrapping.minimap.width);
    try t.expectEqual(.variable, doc.semantic.spans[0].role);
    try t.expect(!manager.applySemantic(slot, &ws, result));
}
