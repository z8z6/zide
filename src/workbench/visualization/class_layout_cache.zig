//! One background translation unit per active layout request. New edits
//! invalidate its key immediately. Never publish output for a stale buffer.
const std = @import("std");
const Scene = @import("scene.zig");
const Layout = @import("../../editor/record_layout/root.zig");
const Settings = @import("../../lsp/settings.zig");
const background = @import("../../background.zig");
const Decl = @import("../../editor/inheritance.zig");
const Allocator = std.mem.Allocator;
const Cache = @This();
const Key = struct { file: u64, offset: usize, revision: u64, context: u64 };
const Task = background.Worker(Analysis);
const Analysis = struct {
    input: Layout.Input,
    layout: Layout = .{},

    pub fn run(self: *Analysis, ctx: background.Context) !void {
        if (!ctx.canceled()) try self.layout.read(ctx.a, ctx.io, self.input);
    }
};

task: ?*Task = null,
key: ?Key = null,
wanted: ?Key = null,
failure: ?anyerror = null,
ready_at: ?f32 = null,

pub fn deinit(self: *Cache, _: Allocator) void {
    if (self.task) |task| task.destroy();
    self.* = .{};
}

pub fn poll(self: *Cache, now: f32) bool {
    if (self.task) |task| {
        if (task.future != null and task.ready()) {
            task.finish() catch |err| {
                self.failure = err;
            };
            return true;
        }
    }
    if (self.ready_at) |at| if (now >= at) {
        self.ready_at = null;
        return true;
    };
    return false;
}

pub fn value(self: *const Cache) ?*const Layout {
    const task = self.task orelse return null;
    if (task.future != null or !std.meta.eql(self.key, self.wanted)) return null;
    return &task.job.layout;
}

fn contextHash(scene: Scene) u64 {
    var h = std.hash.Wyhash.init(scene.ws.tree_version);
    if (scene.tools) |t| for ([_]Settings.Paths{ t.c_includes, t.c_system, t.cpp_includes, t.cpp_system }) |paths| {
        for (paths) |path| {
            h.update(path);
            h.update(&.{0});
        }
        h.update(&.{0});
    };
    for (scene.ws.tabs.items) |*other| {
        if (other == scene.doc or !other.dirty() or !other.isText()) continue;
        h.update(std.mem.asBytes(&other.uid));
        h.update(std.mem.asBytes(&other.revision));
    }
    return h.final();
}

pub fn update(self: *Cache, scene: Scene, ty: Decl.Type, now: f32) !void {
    const desired = Key{ .file = scene.file, .offset = ty.name_offset, .revision = scene.doc.revision, .context = contextHash(scene) };
    if (self.wanted == null or !std.meta.eql(self.wanted.?, desired)) {
        const editing = if (self.wanted) |old| old.file == desired.file and old.revision != desired.revision else false;
        self.wanted = desired;
        self.ready_at = if (editing) now + 0.24 else null;
    }
    if (self.key) |key| if (std.meta.eql(key, desired)) return;
    if (self.task) |task| {
        if (task.future != null) return;
        task.destroy();
        self.task = null;
        self.key = null;
        self.failure = null;
    }
    if (self.ready_at != null) return;
    self.key = desired;
    self.failure = null;
    self.task = start(scene, ty) catch |err| {
        self.failure = err;
        return;
    };
}

fn start(scene: Scene, ty: Decl.Type) !*Task {
    const task = try Task.create(scene.allocator, scene.ws.io);
    errdefer task.destroy();
    const a = task.arena.allocator();
    const doc = scene.doc;
    const ws = scene.ws;
    const tools = try @import("../../lsp/servers.zig").toolsPath(a, ws.io, scene.env.?);
    const dll = try std.fs.path.join(a, &.{ tools, "clang-layout", "bin", "libclang.dll" });
    const root = try a.dupe(u8, ws.rootFor(doc.path));
    const filename = if (doc.untitled) try std.fs.path.join(a, &.{ root, doc.name() }) else doc.path;
    const file = try a.dupeSentinel(u8, filename, 0);
    var buffers: std.ArrayList(Layout.Unsaved) = .empty;
    for (ws.tabs.items) |*tab| {
        if (tab != doc and (tab.untitled or !tab.dirty() or !tab.isText())) continue;
        const contents = try a.dupe(u8, tab.text());
        try buffers.append(a, .{ .filename = if (tab == doc) file else try a.dupeSentinel(u8, tab.path, 0), .contents = contents.ptr, .length = @intCast(contents.len) });
    }
    task.job = .{ .input = .{
        .dll = dll,
        .options = .{ .root = root, .file = file, .language = doc.index.lang, .paths = try Settings.copy(a, scene.tools.?, .clangd) },
        .name = try a.dupe(u8, ty.name),
        .offset = ty.name_offset,
        .buffers = buffers.items,
    } };
    try task.start();
    return task;
}
