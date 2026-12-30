//! Per-document scheduling and an immutable local write. The task owns all
//! memory it touches, so typing, undo and moving tabs never race the writer.
const std = @import("std");
const Doc = @import("document.zig");
const Options = @import("options.zig");
const AutoSave = @This();
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Memory = @import("zide_ui").Memory;

observed: ?u64 = null,
since: u64 = 0,
blocked: bool = false,
remote_pending: bool = false,
job: ?*Write = null,

pub fn due(self: *AutoSave, options: Options, revision: u64, now: u64, focused: bool) bool {
    if (self.observed != revision) {
        self.observed = revision;
        self.since = now;
    }
    if (self.blocked or self.remote_pending or self.job != null) return false;
    return switch (options.auto_save) {
        .off => false,
        .after_delay => now -| self.since >= options.delay_ms,
        .focus_lost => !focused,
    };
}

const Write = struct {
    io: Io,
    a: Allocator,
    document: Allocator,
    path: []const u8,
    previous: []const u8,
    bytes: []u8,
    revision: u64,
    done: std.atomic.Value(bool) = .init(false),
    future: Io.Future(anyerror!void) = undefined,

    fn run(self: *Write) anyerror!void {
        defer self.done.store(true, .release);
        try writeFile(self.io, self.a, self.path, self.previous, self.bytes);
    }
    fn destroy(self: *Write) void {
        self.a.free(self.previous);
        self.document.free(self.bytes);
        self.a.free(self.path);
        self.a.destroy(self);
    }
};

/// Stage and sync first, then compare with the last observed on-disk bytes
/// immediately before replacement. Missing, changed and oversized files
/// leave the editor buffer untouched for explicit conflict resolution.
pub fn writeFile(io: Io, a: Allocator, path: []const u8, previous: ?[]const u8, bytes: []const u8) !void {
    if (bytes.len > Doc.max_bytes) return error.FileTooLarge;
    const dir = Io.Dir.cwd();
    var file = try dir.createFileAtomic(io, path, .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.file.sync(io);
    if (previous) |original| {
        const scratch = Memory.select(a, .scratch);
        const current = dir.readFileAlloc(io, path, scratch, .limited(Doc.max_bytes)) catch |err| switch (err) {
            error.FileNotFound, error.StreamTooLong => return error.FileChanged,
            else => return err,
        };
        defer scratch.free(current);
        if (!std.mem.eql(u8, original, current)) return error.FileChanged;
    }
    try file.replace(io);
}

pub fn start(self: *AutoSave, doc: *const Doc, io: Io) !void {
    std.debug.assert(self.job == null and !doc.untitled and doc.dirty());
    const a = Memory.select(doc.allocator, .background);
    const task = try a.create(Write);
    errdefer a.destroy(task);
    const path = try a.dupe(u8, doc.path);
    errdefer a.free(path);
    const previous = try a.dupe(u8, doc.originalBytes());
    errdefer a.free(previous);
    const bytes = try doc.encode();
    // poll swaps these bytes into the live document without another copy.
    errdefer doc.allocator.free(bytes);
    task.* = .{ .a = a, .document = doc.allocator, .io = io, .path = path, .previous = previous, .bytes = bytes, .revision = doc.revision };
    task.future = try io.concurrent(Write.run, .{task});
    self.job = task;
}

/// Called on the UI thread. A normal tick only joins a completed future.
/// Closing or manually saving the document must first finish any older write.
pub fn finish(self: *AutoSave, doc: *Doc, wait: bool) !bool {
    const task = self.job orelse return false;
    if (!wait and !task.done.load(.acquire)) return false;
    self.job = null;
    defer task.destroy();
    task.future.await(task.io) catch |err| {
        self.blocked = true;
        return err;
    };
    std.debug.assert(std.mem.eql(u8, doc.path, task.path));
    // A dirty text tab has already detached the saved bytes on first edit.
    std.mem.swap([]u8, &doc.saved_bytes.?, &task.bytes);
    doc.saved_revision = task.revision;
    self.blocked = false;
    return true;
}

test "delay restarts on edits, only the captured revision is acknowledged, conflicts stop further writes" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const name = "例子.cpp";
    try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = "\xef\xbb\xbfA\r\n" });
    const path = try tmp.dir.realPathFileAlloc(t.io, name, t.allocator);
    defer t.allocator.free(path);
    var d = try Doc.load(t.allocator, t.io, path);
    defer d.deinit();
    const opt = Options{ .auto_save = .after_delay };
    const state = &d.autosave;
    try d.insert("x");
    try t.expect(!state.due(opt, d.revision, 10, true));
    try d.insert("y");
    try t.expect(!state.due(opt, d.revision, 976, true));
    try t.expect(!state.due(opt, d.revision, 1975, true));
    try t.expect(state.due(opt, d.revision, 1976, true));
    try state.start(&d, t.io);
    try d.insert("z");
    try t.expect(try state.finish(&d, true));
    try t.expect(d.dirty());
    try t.expectEqualStrings("\xef\xbb\xbfxyA\r\n", d.originalBytes());
    const bytes = try tmp.dir.readFileAlloc(t.io, name, t.allocator, .limited(128));
    defer t.allocator.free(bytes);
    try t.expectEqualStrings(d.originalBytes(), bytes);
    try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = "changed elsewhere" });
    try state.start(&d, t.io);
    try t.expectError(error.FileChanged, state.finish(&d, true));
    try t.expect(d.dirty() and state.blocked);
    try t.expect(!state.due(.{ .auto_save = .focus_lost }, d.revision, 4000, false));
    const updated = try tmp.dir.readFileAlloc(t.io, name, t.allocator, .limited(128));
    defer t.allocator.free(updated);
    try t.expectEqualStrings("changed elsewhere", updated);
    try d.save(t.io, path, true);
    try t.expect(!state.blocked and !d.dirty());
    try tmp.dir.deleteFile(t.io, name);
    try d.insert("new");
    try state.start(&d, t.io);
    try t.expectError(error.FileChanged, state.finish(&d, true));
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, name, .{}));
}

test "focus mode leaves active buffers untouched" {
    var state: AutoSave = .{};
    try std.testing.expect(!state.due(.{}, 1, 0, false));
    try std.testing.expect(!state.due(.{ .auto_save = .focus_lost }, 1, 18000, true));
    try std.testing.expect(state.due(.{ .auto_save = .focus_lost }, 1, 18001, false));
}
