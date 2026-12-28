//! Read-only syntax checks for unopened project files. Workers own all paths
//! and buffers. They never open editor tabs, run project code or start tools.
const std = @import("std");
const Doc = @import("document.zig");
const Workspace = @import("workspace.zig");
const registry = @import("../languages/registry.zig");
const Local = @import("../languages/workspace.zig");
const syntax = @import("syntax.zig");
const A = std.mem.Allocator;
const Str = []const u8;
const Scan = @This();

pub const Problem = struct {
    path: Str,
    message: Str,
    row: usize,
    col: usize,
    severity: @FieldType(syntax.Issue, "severity"),
    unit: enum { visual, utf16, byte } = .visual,
    uid: ?u64 = null,
    revision: u64 = 0,

    pub fn fromIndex(doc: *const Doc, i: usize) Problem {
        const issue = doc.index.issues.items[i];
        return .{
            .path = doc.path,
            .message = doc.index.issueMessage(i),
            .severity = issue.severity,
            .row = issue.row,
            .col = issue.col,
            .uid = doc.uid,
            .revision = doc.revision,
        };
    }
    pub fn level(n: usize) @FieldType(syntax.Issue, "severity") {
        return switch (n) {
            1 => .err,
            2 => .warning,
            else => .info,
        };
    }
};

a: A,
io: std.Io,
arena: std.heap.ArenaAllocator,
input: std.heap.ArenaAllocator,
cursor: usize = 0,
paths: std.ArrayList(Str) = .empty,
items: std.ArrayList(Problem) = .empty,
future: ?std.Io.Future(anyerror!void) = null,
stop: std.atomic.Value(bool) = .init(false),
done: std.atomic.Value(bool) = .init(false),
incomplete: bool = false,

fn builtinMode(lang: registry.Language) ?registry.Builtin {
    inline for (comptime std.meta.tags(registry.Builtin)) |mode| {
        if (lang == mode.language()) return mode;
    }
    return null;
}
pub fn supported(lang: registry.Language) bool {
    return lang == .zig or lang == .zon or lang == .zss or builtinMode(lang) != null;
}

pub fn start(ws: *const Workspace, previous: ?*const Scan, changes: []const usize) !*Scan {
    const self = try ws.allocator.create(Scan);
    self.* = .{ .a = ws.allocator, .io = ws.io, .arena = .init(ws.allocator), .input = .init(ws.allocator) };
    errdefer self.destroy();
    if (previous) |old| {
        // After saving recheck just the changed files, keeping the other
        // results independent of the old snapshot's lifetime.
        const a = self.arena.allocator();
        for (old.items.items) |item| {
            const id = ws.findEntry(item.path) orelse continue;
            if (std.mem.findScalar(usize, changes, id) != null) continue;
            var copy = item;
            copy.message = try a.dupe(u8, item.message);
            copy.path = try a.dupe(u8, item.path);
            try self.items.append(a, copy);
        }
        const input = self.input.allocator();
        for (changes) |id| try self.paths.append(input, try input.dupe(u8, ws.entries()[id].path));
        self.cursor = ws.entries().len;
    }
    try self.collect(ws);
    return self;
}

/// Copy bounded batches before dispatch so directory refreshes can replace
/// the index at any time without waiting for disk I/O or pinning its memory.
pub fn collect(self: *Scan, ws: *const Workspace) !void {
    const a = self.input.allocator();
    const end = @min(self.cursor + 1024, ws.entries().len);
    for (ws.entries()[self.cursor..end]) |entry| {
        if (!entry.folder and supported(registry.Language.detect(entry.name())))
            try self.paths.append(a, try a.dupe(u8, entry.path));
    }
    self.cursor = end;
    if (end != ws.entries().len) return;
    self.future = try self.io.concurrent(run, .{self});
}

pub fn finish(self: *Scan) !void {
    defer self.future = null;
    try self.future.?.await(self.io);
}

pub fn destroy(self: *Scan) void {
    self.stop.store(true, .release);
    if (self.future != null) self.finish() catch {};
    self.input.deinit();
    self.arena.deinit();
    self.a.destroy(self);
}

fn run(self: *Scan) anyerror!void {
    defer self.done.store(true, .release);
    defer _ = self.input.reset(.free_all);
    var tmp = std.heap.ArenaAllocator.init(self.a);
    defer tmp.deinit();
    for (self.paths.items) |path| {
        if (self.stop.load(.acquire)) return;
        _ = tmp.reset(.{ .retain_with_limit = 2 << 20 });
        const scratch = tmp.allocator();
        const text = std.Io.Dir.cwd().readFileAlloc(self.io, path, scratch, .limited(2 << 20)) catch {
            self.incomplete = true;
            continue;
        };
        if (!std.unicode.utf8ValidateSlice(text) or std.mem.findScalar(u8, text, 0) != null) {
            self.incomplete = true;
            continue;
        }
        const start_index = self.items.items.len;
        self.check(scratch, path, text) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => self.incomplete = true,
        };
        if (start_index < self.items.items.len) {
            const name = try self.arena.allocator().dupe(u8, path);
            for (self.items.items[start_index..]) |*item| item.path = name;
        }
    }
}

fn check(self: *Scan, tmp: A, path: Str, text: Str) !void {
    const lang = registry.Language.detect(path);
    const a = self.arena.allocator();
    if (builtinMode(lang)) |mode| {
        const file = try Local.File.init(tmp, mode, "", path, text);
        for (file.index.diagnostics.items) |d| {
            const pos = file.lines.position(d.span.start);
            try self.items.append(a, .{
                .path = path,
                .message = try a.dupe(u8, d.message),
                .severity = Problem.level(d.severity),
                .row = pos.line,
                .col = pos.character,
                .unit = .utf16,
            });
        }
        return;
    }
    var doc = try Doc.init(tmp, path, text);
    doc.index.lang = lang;
    try doc.index.checkSyntax(&doc);
    for (0..doc.index.issues.items.len) |i| {
        var problem = Problem.fromIndex(&doc, i);
        problem.path = path;
        problem.uid = null;
        problem.message = try a.dupe(u8, problem.message);
        try self.items.append(a, problem);
    }
}
