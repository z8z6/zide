//! Fast, read-only navigation for C/C++ before clangd has built its index.
//! Prefer exact signature pairs and honor open drafts. Large workspaces use
//! the selected file, its usual companions and live tabs, then defer to LSP.
const std = @import("std");
const background = @import("../background.zig");
const sources = @import("../index/sources.zig");
const Marks = @import("../editor/definition_marks.zig");
const Mark = Marks.Mark;
const Workspace = @import("../editor/workspace.zig");
const Hit = @import("navigation.zig").Hit;
const Language = @import("../languages/registry.zig").Language;
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;
pub const Task = background.Worker(Job);

fn inherits(child: Mark, parent: Mark) bool {
    if (parent.owner.len == 0) return false;
    for (child.bases) |base| if (eq(u8, base.name, parent.owner)) return true;
    return false;
}

fn match(symbol: Mark, other: Mark) bool {
    if (!eq(u8, symbol.name, other.name)) return false;
    if (symbol.kind == .forward) return other.isType() and other.template != .specialization;
    if (other.isType() or other.kind == .forward) return false;
    if (symbol.arity != other.arity or symbol.destructor != other.destructor) return false;
    if (!eq(u8, symbol.owner, other.owner)) {
        if (symbol.signature != other.signature) return false;
        return (symbol.virtual and inherits(other, symbol)) or (symbol.overrides and inherits(symbol, other));
    }
    if (symbol.template != other.template) {
        return symbol.template != .none and other.template != .none;
    }
    return symbol.kind != other.kind and symbol.signature == other.signature;
}

fn lessThan(_: void, x: Hit, y: Hit) bool {
    const order = std.mem.order(u8, x.path, y.path);
    if (order != .eq) return order == .lt;
    if (x.position.line != y.position.line) return x.position.line < y.position.line;
    return x.position.character < y.position.character;
}

pub fn sort(hits: []Hit) void {
    std.mem.sortUnstable(Hit, hits, {}, lessThan);
}

const Job = struct {
    symbol: Mark,
    files: []const sources.File,
    hits: std.ArrayList(Hit) = .empty,

    fn examine(self: *Job, a: Allocator, temp: Allocator, file: []const u8, source: []const u8) !void {
        if (std.mem.find(u8, source, self.symbol.name) == null) return;
        const marks = try Marks.scan(temp, Language.detect(file), source);
        for (marks) |other| {
            if (self.hits.items.len == 512) break;
            if (!match(self.symbol, other)) continue;
            const pos = try @import("protocol.zig").position(source, other.offset);
            const line = std.mem.sliceTo(source[other.offset..], '\n');
            const end = std.mem.findAny(u8, line, "{;\r") orelse line.len;
            const label = std.mem.trimEnd(u8, line[0..end], " \t");
            const name = if (label.len > 180 or label.len == 0) other.name else label;
            try self.hits.append(a, .{
                .name = if (other.owner.len != 0) try std.fmt.allocPrint(a, "{s}::{s}", .{ other.owner, name }) else try a.dupe(u8, name),
                .kind = if (other.isType()) 5 else 12,
                .path = file,
                .position = pos,
            });
        }
    }

    pub fn run(self: *Job, ctx: background.Context) !void {
        var scratch = std.heap.ArenaAllocator.init(@import("zide_ui").Memory.temporary());
        defer scratch.deinit();
        for (self.files) |file| {
            if (ctx.canceled() or self.hits.items.len == 512) break;
            _ = scratch.reset(.retain_capacity);
            const text = file.read(scratch.allocator(), ctx.io) catch |err| {
                if (err == error.OutOfMemory) return err;
                continue;
            };
            try self.examine(ctx.a, scratch.allocator(), file.path, text);
        }
        sort(self.hits.items);
    }
};

pub fn start(a: Allocator, ws: *Workspace, symbol: Mark) !*Task {
    const task = try Task.create(a, ws.io);
    errdefer task.destroy();
    const alloc = task.arena.allocator();
    const doc = ws.doc();
    var files: std.ArrayList(sources.File) = .empty;
    const family: sources.Family = .native;
    for (ws.tabs.items) |*tab| {
        if (tab.untitled or !family.matches(tab.path)) continue;
        try files.append(alloc, .{ .path = try alloc.dupe(u8, tab.path), .draft = try alloc.dupe(u8, tab.text()) });
    }
    const stem = std.fs.path.stem(doc.path);
    for (ws.entries()) |entry| {
        if (entry.folder or !family.matches(entry.path)) continue;
        if (ws.entries().len > 1024 and !std.ascii.eqlIgnoreCase(stem, std.fs.path.stem(entry.path)) and
            !std.ascii.eqlIgnoreCase(symbol.owner, std.fs.path.stem(entry.path)) and
            !std.ascii.eqlIgnoreCase(symbol.name, std.fs.path.stem(entry.path))) continue;
        if (ws.findTab(entry.path) != null) continue;
        try files.append(alloc, .{ .path = try alloc.dupe(u8, entry.path) });
    }
    task.job = .{ .symbol = try symbol.copy(alloc), .files = files.items };
    try task.start();
    return task;
}

test "counterparts preserve qualifiers, owner, method overrides and argument types" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const origin = try Marks.scan(a, .cpp,
        \\struct Source {
        \\  virtual int read(const Sample& input, int count = 1) const = 0;
        \\};
    );
    var job = Job{ .symbol = origin[1], .files = &.{} };
    try job.examine(a, a, "source.cpp",
        \\int Source::read(const Sample& s, float) const { return 0; }
        \\int Source::read(const Sample& s, int n) const { return n; }
        \\int Source::read(const Sample& s, int n) { return 1; }
        \\struct Other { int read(const Sample&, int) const; };
        \\class Buffer : public Source {
        \\  int read(const Sample&, int) const override { return 2; }
        \\};
        \\class Stream : public Source {
        \\  int read(const Sample&, int) const { return 3; }
        \\};
    );
    try t.expectEqual(3, job.hits.items.len);
    try t.expectEqual(1, job.hits.items[0].position.line);
    try t.expectEqual(5, job.hits.items[1].position.line);
    try t.expectEqual(8, job.hits.items[2].position.line);
}
