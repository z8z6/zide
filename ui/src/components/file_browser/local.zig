//! Optional bounded local snapshot for small trees. A large or remote
//! project can supply its own SourceFor(T) without this scanner.
const std = @import("std");
const browser = @import("root.zig");
const Entry = browser.Entry;
const Local = @This();
const Allocator = std.mem.Allocator;

pub const Options = struct {
    max_entries: usize = 4096,
    max_depth: u8 = 12,
    hidden: bool = false,
    exclude: []const []const u8 = &.{},
};

arena: std.heap.ArenaAllocator.State = .{},
source: browser.Source = .{ .items = &.{} },

pub fn deinit(self: *Local, a: Allocator) void {
    self.arena.promote(a).deinit();
    self.* = .{};
}

/// Transactional refresh. On success call FileBrowser.reset() to drop old
/// row IDs. On failure the last source and all its paths remain valid.
pub fn load(self: *Local, a: Allocator, io: std.Io, path: []const u8, options: Options) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const tmp = arena.allocator();
    const root = try tmp.dupe(u8, path);
    const name = std.fs.path.basename(root);
    var scan = Scanner{ .a = tmp, .io = io, .options = options };
    try scan.visit(root, null, 0);
    const roots = try tmp.dupe([]const u8, &.{root});
    self.deinit(a);
    self.* = .{
        .arena = arena.state,
        .source = .{
            .items = scan.list.items,
            .roots = roots,
            .title = if (name.len == 0) root else name,
            .hint = root,
            .truncated = scan.truncated,
        },
    };
}

const Scanner = struct {
    a: Allocator,
    io: std.Io,
    options: Options,
    list: std.ArrayList(Entry) = .empty,
    truncated: bool = false,
    reserved: usize = 0,

    fn before(_: void, x: Entry, y: Entry) bool {
        if (x.folder != y.folder) return x.folder;
        if (std.ascii.eqlIgnoreCase(x.path, y.path)) return std.mem.lessThan(u8, x.path, y.path);
        return std.ascii.lessThanIgnoreCase(x.path, y.path);
    }

    fn visit(self: *Scanner, path: []const u8, parent: ?usize, depth: usize) anyerror!void {
        if (depth > self.options.max_depth or self.reserved >= self.options.max_entries) {
            self.truncated = true;
            return;
        }
        var children: std.ArrayList(Entry) = .empty;
        {
            const dir = try std.Io.Dir.cwd().openDir(self.io, path, .{ .iterate = true });
            defer dir.close(self.io);
            var it = dir.iterate();
            next: while (try it.next(self.io)) |entry| {
                // Do not follow links or walk into an ancestor through a junction.
                if (entry.kind != .file and entry.kind != .directory) continue;
                const name = entry.name;
                if (name.len == 0 or (!self.options.hidden and name[0] == '.') or !std.unicode.utf8ValidateSlice(name)) continue;
                for (self.options.exclude) |skip| if (std.mem.eql(u8, skip, name)) continue :next;
                if (self.reserved >= self.options.max_entries) {
                    self.truncated = true;
                    break;
                }
                try children.append(self.a, .{
                    .path = try std.fs.path.join(self.a, &.{ path, name }),
                    .folder = entry.kind == .directory,
                    .depth = depth,
                    .parent = parent,
                });
                self.reserved += 1;
            }
        }
        std.mem.sort(Entry, children.items, {}, before);
        for (children.items) |child| {
            const id = self.list.items.len;
            try self.list.append(self.a, child);
            if (child.folder) self.visit(child.path, id, depth + 1) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => return err,
                else => self.truncated = true,
            };
        }
    }
};
