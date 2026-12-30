//! Local fallback for the language boundary zig-analyzer cannot traverse.
//! All disk access and C tokenization happen on a cancelable worker. Its
//! result is a normal LSP location and must pass the same ticket checks.
const std = @import("std");
const Paths = @import("../workspace/path.zig");
const Ref = @import("zig_native.zig");
const Modules = @import("zig_modules.zig");
const Symbol = @import("../editor/native_symbol.zig");
const Workspace = @import("../editor/workspace.zig");
const background = @import("../background.zig");
const sources = @import("../index/sources.zig");
const Settings = @import("settings.zig");
const wire = @import("protocol.zig");
const Headers = @import("header_search.zig");
const Allocator = std.mem.Allocator;
const path = std.fs.path;
const Job = @This();
const Fallback = struct { root: []const u8, offset: usize, source: []const u8 };
pub const Task = background.Worker(Job);

ref: Ref = .{},
/// The second pass runs only when the language server returned no definition.
fallback: ?Fallback = null,
origin: []const u8 = "",
files: []const sources.File,
module_source: ?sources.File = null,
dirs: []const []const u8 = &.{},
result: ?wire.Location = null,

/// Only files in the workspace snapshot can supply a wrapper/build script.
/// A literal relative header under a configured include directory is also
/// allowed. Do not follow arbitrary absolute or parent paths from source.
fn snapshot(a: Allocator, ws: *const Workspace, name: []const u8) !?sources.File {
    if (ws.findTab(name)) |i| {
        const doc = &ws.tabs.items[i];
        return .{ .path = try a.dupe(u8, doc.path), .draft = try a.dupe(u8, doc.text()) };
    }
    const id = ws.findEntry(name) orelse return null;
    return .{ .path = try a.dupe(u8, ws.entries()[id].path) };
}

fn moduleSource(a: Allocator, ws: *const Workspace, from: []const u8, module: []const u8) !?sources.File {
    var folder = path.dirname(from) orelse return null;
    if (std.mem.endsWith(u8, module, ".zig")) {
        if (path.isAbsolute(module) or std.mem.findAny(u8, module, "\r\n\x00:") != null) return null;
        const resolved = try path.resolve(a, &.{ folder, module });
        return snapshot(a, ws, resolved);
    }
    while (ws.folders.owner(folder) != null) {
        const build = try path.join(a, &.{ folder, "build.zig" });
        if (try snapshot(a, ws, build)) |found| return found;
        folder = path.dirname(folder) orelse break;
    }
    return null;
}

pub fn start(a: Allocator, ws: *Workspace, settings: *const Settings.Values, env: *const std.process.Environ.Map) !?*Task {
    const doc = ws.doc();
    if (ws.remote() != null or doc.untitled or !std.ascii.eqlIgnoreCase(path.extension(doc.path), ".zig")) return null;
    const task = try Task.create(a, ws.io);
    var keep = false;
    defer if (!keep) task.destroy();
    const alloc = task.arena.allocator();
    const ref = try Ref.at(alloc, doc.text(), doc.caret.pos) orelse return null;
    const module_source = if (ref.module) |module|
        try moduleSource(alloc, ws, doc.path, module) orelse return null
    else
        null;
    const files = try sources.collect(alloc, ws, .native, true);
    const dirs = try Headers.directories(alloc, settings, env);
    if (files.len == 0 and dirs.len == 0) return null;
    task.job = .{ .ref = ref, .origin = try alloc.dupe(u8, doc.path), .files = files, .module_source = module_source, .dirs = dirs };
    try task.start();
    keep = true;
    return task;
}

pub fn startFallback(a: Allocator, ws: *Workspace, settings: *const Settings.Values, env: *const std.process.Environ.Map) !?*Task {
    const doc = ws.doc();
    if (ws.remote() != null or doc.untitled or !std.ascii.eqlIgnoreCase(path.extension(doc.path), ".zig") or ws.folders.owner(doc.path) == null) return null;
    const task = try Task.create(a, ws.io);
    errdefer task.destroy();
    const alloc = task.arena.allocator();
    const source = try alloc.dupe(u8, doc.text());
    const origin = try alloc.dupe(u8, doc.path);
    var buffers: std.ArrayList(sources.File) = .empty;
    try buffers.append(alloc, .{ .path = origin, .draft = source });
    for (ws.tabs.items) |*tab| {
        if (tab.uid == doc.uid or tab.untitled or !tab.isText() or !tab.dirty()) continue;
        if (!std.mem.endsWith(u8, tab.path, ".zig") and !std.mem.endsWith(u8, tab.path, ".zig.zon") and
            !@import("../languages/registry.zig").Language.isHeader(tab.path)) continue;
        try buffers.append(alloc, .{ .path = try alloc.dupe(u8, tab.path), .draft = try alloc.dupe(u8, tab.text()) });
    }
    task.job = .{
        .origin = origin,
        .fallback = .{ .root = try alloc.dupe(u8, ws.languageRoot(doc)), .offset = doc.caret.pos, .source = source },
        .files = buffers.items,
        .dirs = try Headers.directories(alloc, settings, env),
    };
    try task.start();
    return task;
}

fn resolveFallback(self: *Job, ctx: background.Context, q: Fallback) !void {
    var resolver = Modules{ .a = ctx.a, .io = ctx.io, .root = q.root, .buffers = self.files, .stop = ctx.stop };
    const target = try resolver.resolve(self.origin, q.source, q.offset) orelse return;
    self.result = switch (target) {
        .source => |loc| loc,
        .translated => |c| try Headers.fromFile(ctx, self.files, self.dirs, c.header, c.symbol),
    };
}

fn affinity(file: []const u8, headers: []const []const u8) u8 {
    var same: u8 = 0;
    for (headers) |name| {
        if (Paths.hasSuffix(file, name)) return 60;
        if (std.ascii.eqlIgnoreCase(path.stem(name), path.stem(file))) same = 40;
    }
    return same;
}

const Best = struct {
    score: u16 = 0,
    location: ?wire.Location = null,
    tied: bool = false,

    fn add(self: *Best, score: u16, file: []const u8, text: []const u8, offset: usize) !void {
        if (self.score > score) return;
        if (self.score == score and self.location != null) {
            if (!Paths.equal(self.location.?.path, file)) self.tied = true;
            return;
        }
        self.* = .{ .score = score, .location = .{ .path = file, .position = try wire.position(text, offset) } };
    }

    fn examine(self: *Best, ref: Ref, file: sources.File, rank: u8, io: std.Io, temp: Allocator) !void {
        if (ref.symbol.len == 0 and rank != 60) return;
        const text = file.read(temp, io) catch |err| {
            if (err == error.OutOfMemory) return err;
            return;
        };
        if (ref.symbol.len == 0) return self.add(1, file.path, text, 0);
        const is_header = @import("../languages/registry.zig").Language.isHeader(file.path);
        const match = Symbol.find(text, ref.symbol, is_header) orelse return;
        var weight: u16 = rank;
        if (!is_header) {
            for (ref.headers) |h| {
                if (std.mem.find(u8, text, path.basename(h)) != null) {
                    weight = @max(weight, 50);
                    break;
                }
            }
        }
        const priority: u16 = switch (match.kind) {
            .body => if (is_header) 350 else 400,
            .data => 260,
            .macro => 180,
            .declaration => 100,
        };
        try self.add(priority + weight, file.path, text, match.offset);
    }

    fn unique(self: Best) ?wire.Location {
        return if (self.tied) null else self.location;
    }
};

fn resolveModule(self: *Job, ctx: background.Context, temp: Allocator) !bool {
    const module = self.ref.module orelse return true;
    const file = self.module_source orelse return false;
    const source = try temp.dupeSentinel(u8, try file.read(temp, ctx.io), 0);
    if (std.mem.endsWith(u8, module, ".zig")) {
        self.ref = try Ref.wrapper(ctx.a, source, self.ref.symbol) orelse return false;
    } else {
        const name = Ref.translatedHeader(source, module, self.origin) orelse return false;
        const headers = try ctx.a.alloc([]const u8, 1);
        headers[0] = try ctx.a.dupe(u8, name);
        self.ref.headers = headers;
    }
    return true;
}

pub fn run(self: *Job, ctx: background.Context) !void {
    if (self.fallback) |q| return self.resolveFallback(ctx, q);
    var scratch = std.heap.ArenaAllocator.init(@import("zide_ui").Memory.temporary());
    defer scratch.deinit();
    const temp = scratch.allocator();
    if (!try self.resolveModule(ctx, temp)) return;
    var best = Best{};
    // First examine matching header/source pairs. In the common case a
    // unique body in the matching .c avoids reading the rest of the tree.
    for ([_]bool{ true, false }) |preferred| {
        for (self.files) |file| {
            if (ctx.canceled()) return;
            const rank = affinity(file.path, self.ref.headers);
            if ((rank > 0) != preferred) continue;
            _ = scratch.reset(.retain_capacity);
            try best.examine(self.ref, file, rank, ctx.io, temp);
        }
        if (self.ref.symbol.len == 0 or (best.score >= 440 and !best.tied)) break;
    }
    if (best.score < 160 and !best.tied and (self.ref.symbol.len != 0 or best.location == null)) {
        if (try Headers.find(ctx, self.files, self.dirs, self.ref.headers, self.ref.symbol)) |loc| {
            self.result = loc;
            return;
        }
    }
    self.result = best.unique();
}

test "a Zig call prefers the actual C body, ignores other call sites and preserves UTF-16" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var flag = std.atomic.Value(bool).init(false);
    const ctx = background.Context{ .io = std.testing.io, .a = arena.allocator(), .stop = &flag };
    var job = Job{
        .ref = .{ .symbol = "mix", .headers = &.{"audio/sample.h"} },
        .files = &.{
            .{ .path = "E:\\include\\audio\\sample.h", .draft = "int mix(int);" },
            .{ .path = "E:\\use.c", .draft = "int call(void) {return mix(1);}" },
            .{ .path = "E:\\src\\render.c", .draft = "#include \"audio/sample.h\"\r\n/*🎵*/ int mix(int n) { return n; }" },
        },
    };
    try job.run(ctx);
    try std.testing.expectEqualStrings("E:\\src\\render.c", job.result.?.path);
    try std.testing.expectEqual(1, job.result.?.position.line);
    try std.testing.expectEqual(11, job.result.?.position.character);
    job.ref.symbol = "";
    try job.run(ctx);
    try std.testing.expectEqualStrings("E:\\include\\audio\\sample.h", job.result.?.path);
}

test "equally plausible C definitions do not redirect to a random file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var flag = std.atomic.Value(bool).init(false);
    var job = Job{
        .ref = .{ .symbol = "reset" },
        .files = &.{
            .{ .path = "one.c", .draft = "void reset(void) {}" },
            .{ .path = "two.c", .draft = "void reset(void) {}" },
        },
    };
    try job.run(.{ .a = arena.allocator(), .io = std.testing.io, .stop = &flag });
    try std.testing.expect(job.result == null);
}
