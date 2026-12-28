//! Serial, asynchronous directory reader shared by local and custom pickers.
//! Provider callbacks borrow their context until pick() returns.
const std = @import("std");
const path = std.fs.path;
const Allocator = std.mem.Allocator;
const Directory = @This();

pub const Provider = struct {
    root: []const u8,
    label: []const u8,
    context: *anyopaque,
    /// Worker thread. Allocate every entry and its name from the supplied
    /// arena. Return true when the listing was truncated.
    read: *const fn (*anyopaque, std.Io, Allocator, []const u8, *const std.atomic.Value(bool), *std.ArrayList(Entry)) anyerror!bool,
    /// Resolve typed input using the provider's own path and root rules.
    resolve: *const fn (Allocator, []const u8, []const u8, ?[]const u8) anyerror![]const u8,
    /// Interrupt blocking reads. Called from the UI thread before joining.
    stop: ?*const fn (*anyopaque, std.Io) void = null,
    reset: ?*const fn (*anyopaque) void = null,
    describe: ?*const fn (anyerror) ?[]const u8 = null,
    timeout_ms: u32 = 0,
};

pub const Entry = struct {
    name: []const u8,
    folder: bool,
    selected: bool = false,

    fn less(_: void, a: Entry, b: Entry) bool {
        if (a.folder != b.folder) return a.folder;
        if (std.ascii.eqlIgnoreCase(a.name, b.name)) return std.mem.lessThan(u8, a.name, b.name);
        return std.ascii.lessThanIgnoreCase(a.name, b.name);
    }
};
pub const Page = struct {
    arena: std.heap.ArenaAllocator.State = .{},
    folder: []const u8 = "",
    entries: []Entry = &.{},
    truncated: bool = false,

    pub fn deinit(self: *Page, a: Allocator) void {
        self.arena.promote(a).deinit();
        self.* = .{};
    }
};

pub fn parent(folder: []const u8, root: ?[]const u8) ?[]const u8 {
    const boundary = root orelse return path.dirname(folder);
    if (folder.len <= boundary.len) return null;
    const split = std.mem.findScalarLast(u8, folder, '/') orelse return null;
    return folder[0..@max(split, boundary.len)];
}

pub fn resolve(self: *const Directory, a: Allocator, folder: []const u8, value: []const u8) ![]const u8 {
    if (std.mem.findScalar(u8, value, 0) != null or value.len == 0) return error.InvalidPath;
    if (self.provider) |p| return p.resolve(a, folder, value, p.root);
    return path.resolveAlloc(a, &.{ folder, value });
}

const Result = anyerror!Page;
a: Allocator,
io: std.Io,
provider: ?Provider = null,
future: ?std.Io.Future(Result) = null,
done: std.atomic.Value(bool) = .init(false),
stopped: std.atomic.Value(bool) = .init(false),
page: Page = .{},
started_at: std.Io.Timestamp = undefined,
timed_out: bool = false,

pub fn rootPath(self: *const Directory) ?[]const u8 {
    return if (self.provider) |p| p.root else null;
}

fn interrupt(self: *Directory) void {
    self.stopped.store(true, .release);
    if (self.provider) |p| if (p.stop) |stop| stop(p.context, self.io);
}

pub fn deinit(self: *Directory) void {
    if (self.future) |*future| {
        if (!self.timed_out) self.interrupt();
        const result = if (self.provider == null) future.cancel(self.io) else future.await(self.io);
        if (result) |value| {
            var pending = value;
            pending.deinit(self.a);
        } else |_| {}
    }
    self.page.deinit(self.a);
}

pub fn request(self: *Directory, folder: []const u8) !void {
    if (self.future != null) return error.DirectoryBusy;
    const copy = try self.a.dupe(u8, folder);
    errdefer self.a.free(copy);
    self.started_at = std.Io.Clock.awake.now(self.io);
    self.stopped.store(false, .release);
    self.done.store(false, .release);
    self.future = try self.io.concurrent(worker, .{ self, copy });
}

pub fn poll(self: *Directory) !bool {
    const future = if (self.future) |*f| f else return false;
    if (!self.done.load(.acquire)) {
        if (self.provider) |p| {
            if (p.timeout_ms != 0 and !self.timed_out and self.started_at.durationTo(std.Io.Clock.awake.now(self.io)).toMilliseconds() >= p.timeout_ms) {
                self.timed_out = true;
                self.interrupt();
            }
        }
        return false;
    }
    const result = future.await(self.io);
    self.future = null;
    if (self.timed_out) {
        if (result) |value| {
            var pending = value;
            pending.deinit(self.a);
        } else |_| {}
        const p = self.provider.?;
        if (p.reset) |reset| reset(p.context);
        self.timed_out = false;
        return error.DirectoryTimeout;
    }
    const next = try result;
    self.page.deinit(self.a);
    self.page = next;
    return true;
}

fn worker(self: *Directory, folder: []const u8) Result {
    defer self.done.store(true, .release);
    defer self.a.free(folder);
    var arena = std.heap.ArenaAllocator.init(self.a);
    errdefer arena.deinit();
    const tmp = arena.allocator();
    var entries: std.ArrayList(Entry) = .empty;
    var truncated = false;
    const absolute = try tmp.dupe(u8, folder);
    if (self.provider) |p| {
        truncated = try p.read(p.context, self.io, tmp, folder, &self.stopped, &entries);
        for (entries.items) |entry| {
            if (entry.name.len == 0 or !std.unicode.utf8ValidateSlice(entry.name)) return error.InvalidPath;
        }
    } else {
        const dir = try std.Io.Dir.cwd().openDir(self.io, folder, .{ .iterate = true });
        defer dir.close(self.io);
        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (self.stopped.load(.acquire)) return error.Canceled;
            if (!std.unicode.utf8ValidateSlice(entry.name)) continue;
            const is_folder = switch (entry.kind) {
                .directory => true,
                .file => false,
                .sym_link => (dir.statFile(self.io, entry.name, .{}) catch continue).kind == .directory,
                else => continue,
            };
            try entries.append(tmp, .{ .name = try tmp.dupe(u8, entry.name), .folder = is_folder });
        }
    }
    std.mem.sort(Entry, entries.items, {}, Entry.less);
    return .{ .arena = arena.state, .folder = absolute, .entries = entries.items, .truncated = truncated };
}
