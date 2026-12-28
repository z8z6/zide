//! Read the selected CMake target's type and executable lazily, without
//! blocking a frame or opening thousands of target files on project load.
const std = @import("std");
const m = @import("model.zig");
const cmake = @import("cmake.zig");
const Io = std.Io;
const Selection = @This();

arena: std.heap.ArenaAllocator,
ctx: m.Context,
target: m.Target,
io: Io,
future: ?Io.Future(void) = null,
done: std.atomic.Value(bool) = .init(false),
artifact: ?m.Str = null,

fn inspect(self: *Selection) void {
    defer self.done.store(true, .release);
    self.artifact = cmake.executable(self.arena.allocator(), self.io, self.ctx, self.target) catch null;
}
pub fn matches(self: *const Selection, ctx: m.Context, t: m.Target) bool {
    return m.eq(self.ctx.reply_dir, ctx.reply_dir) and m.eq(self.target.file, t.file);
}
pub fn request(a: m.Allocator, io: Io, ctx: m.Context, item: m.Target) !*Selection {
    const self = try a.create(Selection);
    errdefer a.destroy(self);
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const mem = arena.allocator();
    const reply = try mem.dupe(u8, ctx.reply_dir);
    const dir = try mem.dupe(u8, ctx.binary);
    const file = try mem.dupe(u8, item.file);
    self.* = .{
        .arena = arena,
        .io = io,
        .ctx = .{ .kind = .cmake, .title = "", .root = "", .binary = dir, .reply_dir = reply },
        .target = .{ .name = "", .file = file },
    };
    self.future = try io.concurrent(inspect, .{self});
    return self;
}
pub fn poll(self: *Selection) bool {
    const future = if (self.future) |*f| f else return false;
    if (!self.done.load(.acquire)) return false;
    future.await(self.io);
    self.future = null;
    return true;
}
pub fn destroy(self: *Selection) void {
    if (self.future) |*f| f.cancel(self.io);
    const a = self.arena.child_allocator;
    self.arena.deinit();
    a.destroy(self);
}
