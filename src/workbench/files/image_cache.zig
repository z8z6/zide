//! Bounded asynchronous decoding shared by the file browser and Markdown.
//! Each client marks live paths between begin and finish. The render loop
//! publishes images only at frame boundaries, after a worker has finished.
const std = @import("std");
const Image = @import("zide_ui").Image;
const Memory = @import("zide_ui").Memory;
const paths = @import("../../workspace/path.zig");
const background = @import("../../background.zig");
const Task = background.Worker(Decode);
const Allocator = std.mem.Allocator;
const Cache = @This();
const budget = 64 * 1024 * 1024;
const max_entries = 64;

const Decode = struct {
    path: []const u8,
    root: []const u8,
    max_pixels: u32,
    max_side: u32,
    picture: ?Image = null,
    stamp: ?Stamp = null,

    pub fn run(self: *Decode, ctx: background.Context) !void {
        if (ctx.canceled()) return;
        const cwd = std.Io.Dir.cwd();
        self.stamp = Stamp.read(ctx.io, self.path) orelse return;
        const physical = try cwd.realPathFileAlloc(ctx.io, self.path, ctx.a);
        if (!paths.descendant(self.root, physical) or ctx.canceled()) return;
        // Do not retain compressed input in the long-lived worker arena.
        const temp = Memory.temporary();
        const bytes = try cwd.readFileAlloc(ctx.io, physical, temp, .limited(Image.max_file_bytes + 1));
        defer temp.free(bytes);
        if (ctx.canceled()) return;
        self.picture = try Image.decode(ctx.a, bytes, .{ .max_side = self.max_side, .max_pixels = self.max_pixels });
    }
};

const Stamp = struct {
    modified: i128,
    size: u64,

    fn read(io: std.Io, file: []const u8) ?Stamp {
        const s = std.Io.Dir.cwd().statFile(io, file, .{}) catch return null;
        return if (s.kind == .file) .{ .modified = s.mtime.nanoseconds, .size = s.size } else null;
    }
};

const Entry = struct {
    task: *Task,
    used: bool = true,
    state: enum { waiting, decoding, ready } = .waiting,

    fn picture(self: *const Entry) ?*const Image {
        if (self.state != .ready) return null;
        return if (self.task.job.picture) |*p| p else null;
    }
};

max_side: u32 = 2048,
entries: std.ArrayList(Entry) = .empty,
bytes: usize = 0,
file: ?u64 = null,
next_check: f32 = 0,
check_index: usize = 0,

pub fn deinit(self: *Cache, a: Allocator) void {
    for (self.entries.items) |e| e.task.destroy();
    self.entries.deinit(Memory.select(a, .cache));
    self.* = .{ .max_side = self.max_side };
}

pub fn begin(self: *Cache, a: Allocator, file: u64) void {
    if (file != self.file) self.deinit(a);
    self.file = file;
    for (self.entries.items) |*e| e.used = false;
}

pub fn finish(self: *Cache) void {
    var i: usize = self.entries.items.len;
    while (i > 0) {
        i -= 1;
        const e = &self.entries.items[i];
        // Let an in-flight decode retire on its own. Changing a folder or
        // scrolling quickly should not block the UI thread on a codec.
        if (!e.used and e.state != .decoding) self.drop(i);
    }
    self.schedule();
}

fn drop(self: *Cache, i: usize) void {
    const e = self.entries.orderedRemove(i);
    if (e.picture()) |p| self.bytes -= p.pixels.len;
    e.task.destroy();
}

fn schedule(self: *Cache) void {
    for (self.entries.items) |e| if (e.state == .decoding) return;
    for (self.entries.items) |*e| {
        if (!e.used or e.state != .waiting or self.bytes >= budget) continue;
        e.task.job.max_pixels = @intCast(@min(self.max_side * self.max_side, (budget - self.bytes) / 4));
        e.task.start() catch {
            e.state = .ready;
            continue;
        };
        e.state = .decoding;
        break;
    }
}

/// Publish completed images at frame boundaries only. Check at most one local
/// timestamp per interval, including missing images that have since appeared.
pub fn poll(self: *Cache, now: f32) bool {
    if (self.entries.items.len == 0) return false;
    for (self.entries.items, 0..) |*e, idx| {
        if (e.state != .decoding or !e.task.ready()) continue;
        e.task.finish() catch {};
        e.state = .ready;
        if (e.picture()) |p| self.bytes += p.pixels.len;
        if (!e.used) {
            self.drop(idx);
            self.schedule();
            return true;
        }
        self.schedule();
        return e.picture() != null;
    }
    if (now < self.next_check) return false;
    self.next_check = now + @max(0.125, 1 / @as(f32, @floatFromInt(self.entries.items.len)));
    const i = self.check_index % self.entries.items.len;
    self.check_index +%= 1;
    const e = self.entries.items[i];
    if (e.state == .ready and !std.meta.eql(e.task.job.stamp, Stamp.read(e.task.io, e.task.job.path))) {
        self.drop(i);
        return true;
    }
    return false;
}

pub fn get(self: *Cache, a: Allocator, io: std.Io, root: []const u8, path: []const u8) !?*const Image {
    for (self.entries.items) |*e| {
        if (!paths.equal(path, e.task.job.path) or !paths.equal(root, e.task.job.root)) continue;
        e.used = true;
        return e.picture();
    }
    if (self.entries.items.len >= max_entries) return null;
    const task = try Task.createFor(a, io, .cache);
    errdefer task.destroy();
    const arena = task.arena.allocator();
    task.job = .{ .path = try arena.dupe(u8, path), .root = try arena.dupe(u8, root), .max_pixels = 0, .max_side = self.max_side };
    try self.entries.append(Memory.select(a, .cache), .{ .task = task });
    return null;
}
