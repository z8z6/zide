//! Logical sizes of regular files. Only the five managed subdirectories and
//! local .zide directories are scanned. Never walk an entire project or SSH.
const std = @import("std");
const Storage = @import("paths.zig");
const Usage = @This();
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Flag = std.atomic.Value(bool);

pub const Size = struct {
    bytes: u64 = 0,
    files: u64 = 0,
    partial: bool = false,
    missing: bool = false,

    fn add(self: *Size, value: Size) void {
        self.bytes +|= value.bytes;
        self.files +|= value.files;
        self.partial = self.partial or value.partial;
    }
};

pub const Entry = struct {
    path: []const u8,
    size: Size = .{},
};

pub const Report = struct {
    arena: std.heap.ArenaAllocator.State,
    global: []Entry,
    projects: []Entry,
    global_size: Size = .{},
    project_size: Size = .{},

    fn init(a: Allocator, storage: *const Storage, roots: []const []const u8) !Report {
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const tmp = arena.allocator();
        const global = try tmp.alloc(Entry, if (storage.problem == null) Storage.categories.len else 0);
        for (global, 0..) |*entry, i| entry.* = .{ .path = try tmp.dupe(u8, storage.location.paths[i]) };
        const projects = try tmp.alloc(Entry, roots.len);
        for (projects, roots) |*entry, root| entry.* = .{ .path = try std.fs.path.join(tmp, &.{ root, Storage.project_dir }) };
        return .{ .arena = arena.state, .global = global, .projects = projects };
    }

    fn deinit(self: *Report, a: Allocator) void {
        self.arena.promote(a).deinit();
        self.* = undefined;
    }
};

/// Each running task owns a snapshot of its paths. Changing a workspace or
/// selecting a different data drive can discard an old scan without waiting.
report: ?Report = null,
future: ?std.Io.Future(Report) = null,
done: Flag = .init(false),
discard: Flag = .init(false),
visible: bool = false,
dirty: bool = true,
failed: bool = false,

pub fn deinit(self: *Usage, a: Allocator, io: std.Io) void {
    self.reset(a);
    if (self.future) |*future| {
        var old = future.cancel(io);
        old.deinit(a);
    }
    self.* = .{};
}

pub fn reset(self: *Usage, a: Allocator) void {
    self.discard.store(true, .release);
    if (self.report) |*old| old.deinit(a);
    self.report = null;
    self.dirty = true;
    self.failed = false;
}

pub fn refresh(self: *Usage) void {
    self.dirty = true;
}

pub fn update(self: *Usage, a: Allocator, io: std.Io, storage: *const Storage, roots: []const []const u8, visible: bool) bool {
    var changed = false;
    if (visible and !self.visible and self.future == null) self.refresh();
    self.visible = visible;
    if (self.future) |*future| {
        if (!self.done.load(.acquire)) return false;
        var next = future.await(io);
        self.future = null;
        if (self.discard.load(.acquire)) {
            next.deinit(a);
        } else {
            if (self.report) |*old| old.deinit(a);
            self.report = next;
            changed = true;
        }
    }
    if (visible and self.dirty) {
        self.dirty = false;
        self.failed = false;
        self.start(a, io, storage, roots) catch {
            self.failed = true;
        };
        changed = true;
    }
    return visible and changed;
}

fn start(self: *Usage, a: Allocator, io: std.Io, storage: *const Storage, roots: []const []const u8) !void {
    var request = try Report.init(a, storage, roots);
    errdefer request.deinit(a);
    self.discard.store(false, .release);
    self.done.store(false, .release);
    self.future = try io.concurrent(worker, .{ self, a, io, request });
}

fn worker(self: *Usage, a: Allocator, io: std.Io, request: Report) Report {
    defer self.done.store(true, .release);
    var result = request;
    for (result.global) |*entry| {
        if (self.discard.load(.acquire)) return result;
        entry.size = measure(a, io, entry.path, &self.discard);
        result.global_size.add(entry.size);
    }
    for (result.projects) |*entry| {
        if (self.discard.load(.acquire)) return result;
        entry.size = measure(a, io, entry.path, &self.discard);
        result.project_size.add(entry.size);
    }
    return result;
}

fn measure(a: Allocator, io: std.Io, folder: []const u8, discard: *const Flag) Size {
    const cwd = Dir.cwd();
    const stat = cwd.statFile(io, folder, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .{ .missing = true },
        else => return .{ .partial = true },
    };
    if (stat.kind != .directory) return .{ .partial = true };
    const dir = cwd.openDir(io, folder, .{ .iterate = true, .follow_symlinks = false }) catch return .{ .partial = true };
    defer dir.close(io);
    var it = dir.walkSelectively(a) catch return .{ .partial = true };
    defer it.deinit();
    var size: Size = .{};
    while (!discard.load(.acquire)) {
        const entry = it.next(io) catch |err| {
            size.partial = true;
            // The walker drops unreadable directories. Other subtrees can
            // still provide a useful lower bound on the total.
            if (err == error.OutOfMemory or err == error.Canceled) break;
            continue;
        } orelse break;
        switch (entry.kind) {
            .directory => it.enter(io, entry) catch {
                size.partial = true;
            },
            .file => {
                const file = entry.dir.statFile(io, entry.basename, .{ .follow_symlinks = false }) catch {
                    size.partial = true;
                    continue;
                };
                if (file.kind != .file) continue;
                size.bytes +|= file.size;
                size.files +|= 1;
            },
            else => {}, // no symbolic links or Windows junctions
        }
    }
    return size;
}

test "statistics count nested files and distinguish missing and unreadable roots" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "cache/zig/nested");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "cache/top", .data = "abc" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "cache/zig/nested/global", .data = "12345" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "unrelated", .data = "ignore" });
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const flag = Flag.init(false);
    const cache = try std.fs.path.join(a, &.{ base, "cache" });
    try t.expectEqualDeep(Size{ .bytes = 8, .files = 2 }, measure(t.allocator, t.io, cache, &flag));
    try t.expect(measure(t.allocator, t.io, try std.fs.path.join(a, &.{ base, ".zide" }), &flag).missing);
    try t.expect(measure(t.allocator, t.io, try std.fs.path.join(a, &.{ base, "unrelated" }), &flag).partial);
}
