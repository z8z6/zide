//! One formatting operation per layer. Keep the input, settings and result
//! independent of the UI allocator's current frame and of later tab changes.
const std = @import("std");
const App = @import("../app.zig");
const Layer = @import("../layers.zig").Layer;
const Settings = @import("../../format/settings.zig");
const Doc = @import("../../editor/document.zig");
const Text = @import("../../format/text.zig");
const Client = @import("../../lsp/client.zig");
const Io = std.Io;
const Job = @This();

const Target = struct {
    uid: u64,
    revision: u64,
    serial: u64,
    path: []const u8,

    fn valid(self: Target, doc: *const Doc) bool {
        return self.uid == doc.uid and self.revision == doc.revision and self.serial == doc.serial and std.mem.eql(u8, self.path, doc.path);
    }
};

arena: ?std.heap.ArenaAllocator = null,
target: Target = undefined,
config: Settings.Config = .{},
ticket: ?u64 = null,
started: u64 = 0,
future: ?Io.Future(anyerror![]const u8) = null,
done: std.atomic.Value(bool) = .init(false),
detail: []const u8 = "",

pub fn busy(self: *const Job) bool {
    return self.arena != null;
}

pub fn deinit(self: *Job, io: Io) void {
    if (self.future) |*future| _ = future.cancel(io) catch {};
    if (self.arena) |*arena| arena.deinit();
    self.* = .{};
}

fn worker(self: *Job, io: Io, environment: ?std.process.Environ.Map, root: []const u8, source: []const u8) anyerror![]const u8 {
    defer self.done.store(true, .release);
    const a = self.arena.?.allocator();
    const raw = if (environment) |*env|
        try @import("../../format/external.zig").run(a, io, env, self.config, self.target.path, root, source, &self.detail)
    else
        try @import("../../format/builtin.zig").render(a, self.target.path, source, self.config);
    return Text.normalize(a, .detect(self.target.path), self.config, raw);
}

pub fn start(self: *Job, app: *App) !void {
    if (self.busy()) return app.tell(false, "正在格式化当前文件…", .{});
    const layer = app.layer;
    const ws = &layer.ws;
    const doc = ws.doc();
    const lang = Settings.Language.detect(doc.path);
    const config = app.formatters.get(lang);
    const provider = config.resolved(lang);
    if (provider == .off) return app.tell(false, "此语言已关闭格式化", .{});
    if (provider == .external and config.executable.len == 0) return app.tell(false, "请先在语言配置中选择格式化程序", .{});
    self.arena = .init(@import("zide_ui").Memory.select(app.allocator, .background));
    errdefer self.deinit(ws.io);
    const a = self.arena.?.allocator();
    self.started = @import("win").api.GetTickCount64();
    self.target = .{ .uid = doc.uid, .revision = doc.revision, .serial = doc.serial, .path = try a.dupe(u8, doc.path) };
    self.config = try config.clone(a);
    layer.language.trigger = null;
    if (provider == .lsp) {
        const manager = &layer.language.manager;
        manager.settings = &app.language_settings;
        try manager.submitRequest(ws, app.process.environ_map, layer.ordinal, .formatting, config.lsp_options, false, config.options());
        self.ticket = manager.ticket;
        return;
    }
    // A remote path is not a local process working directory. Explicit
    // filters still work over stdin without writing the document to disk.
    const root = try a.dupe(u8, if (ws.remote() == null) ws.rootFor(doc.path) else app.layers.storage.location.root);
    const env = if (provider == .external) try app.layers.storage.buildEnvironment(a, app.process.environ_map, root) else null;
    const source = try a.dupe(u8, doc.text());
    self.future = try ws.io.concurrent(worker, .{ self, ws.io, env, root, source });
}

fn finish(self: *Job, app: *App, layer: *Layer, result: anyerror![]const u8) !void {
    defer self.deinit(layer.ws.io);
    const ws = &layer.ws;
    const index = ws.findUid(self.target.uid) orelse return;
    const doc = &ws.tabs.items[index];
    if (!self.target.valid(doc)) {
        if (app.layer == layer) app.tell(false, "文件已更改，已忽略旧的格式化结果", .{});
        return;
    }
    const data = result catch |err| {
        if (app.layer != layer) return app.backgroundError(layer, err);
        switch (err) {
            error.FormattingUnsupported => app.tell(false, "语言服务不支持格式化，请在语言配置中选择其他格式化器", .{}),
            error.InvalidFormatSource, error.InvalidStylesheet => app.tell(false, "请先修正语法错误，再格式化文件", .{}),
            error.MissingFormatterConfig => app.tell(false, "请先选择格式化配置文件", .{}),
            else => app.tell(true, "格式化失败   {s}", .{if (self.detail.len > 0) self.detail else @errorName(err)}),
        }
        return;
    };
    const changed = try Text.apply(doc, data);
    if (changed) {
        try doc.index.update(doc);
        layer.search_panel.refresh_pending = true;
        if (ws.active == index) {
            layer.language.cancel();
            layer.view.caret.valid = false;
            if (app.layer == layer and app.overlay.mode == .completion) app.overlay.close();
        }
        app.desk.invalidate();
    }
    if (app.layer == layer and ws.active == index) {
        if (changed) app.tell(false, "已格式化   {s}", .{doc.name()}) else app.tell(false, "无需格式化", .{});
    }
}

pub fn receive(self: *Job, app: *App, layer: *Layer, target: Client.Target, answer: Client.Answer) !bool {
    const ticket = self.ticket orelse return false;
    if (target.ticket != ticket or target.uid != self.target.uid or (answer != .formatting and answer != .failure)) return false;
    if (ticket != layer.language.manager.ticket or target.revision != self.target.revision) {
        self.deinit(layer.ws.io);
        return true;
    }
    if (answer == .failure) {
        try self.finish(app, layer, answer.failure);
    } else {
        const result = Text.normalize(self.arena.?.allocator(), .detect(self.target.path), self.config, answer.formatting);
        try self.finish(app, layer, result);
    }
    return true;
}

pub fn poll(self: *Job, app: *App, layer: *Layer, now: u64) !void {
    if (!self.busy()) return;
    if (self.ticket) |ticket| {
        const manager = &layer.language.manager;
        if (manager.ticket != ticket or layer.ws.findUid(self.target.uid) == null) {
            self.deinit(layer.ws.io);
        } else if (!self.target.valid(layer.ws.doc())) {
            manager.cancel();
            try self.finish(app, layer, error.StaleLanguageResult);
        } else if (now -| self.started > 95000 or (if (manager.forDoc(&layer.ws, layer.ws.doc())) |slot| slot.state == .failed else true)) {
            manager.cancel();
            try self.finish(app, layer, error.LanguageUnavailable);
        }
        return;
    }
    if (!self.done.load(.acquire)) return;
    const data = self.future.?.await(layer.ws.io);
    self.future = null;
    try self.finish(app, layer, data);
}

test "pending formatting ignores edited, renamed or replaced documents" {
    const t = std.testing;
    var doc = try Doc.init(t.allocator, "code.zig", "const x=1;");
    defer doc.deinit();
    const target = Target{ .uid = 0, .revision = doc.revision, .serial = doc.serial, .path = "code.zig" };
    try t.expect(target.valid(&doc));
    doc.uid += 1;
    try t.expect(!target.valid(&doc));
    doc.uid -= 1;
    try doc.insert(" ");
    try t.expect(!target.valid(&doc));
    try doc.undo(false);
    try t.expect(!target.valid(&doc));
}
