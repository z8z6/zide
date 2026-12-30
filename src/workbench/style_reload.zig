const std = @import("std");
const Context = @import("zide_ui").Context;
const Stylesheet = @import("zide_ui").Style;
const DirectoryWatch = @import("win").DirectoryWatch;

const Reload = @This();

const source_limit = 64 * 1024;
const verify_every = 16;

pub const Result = union(enum) {
    unchanged,
    applied,
    invalid: Stylesheet.Diagnostic,
    unreadable: anyerror,
};

allocator: std.mem.Allocator,
io: std.Io,
path: []const u8,
last_source: ?[]u8 = null,
skipped: u8 = 0,
read_error: ?anyerror = null,

pub fn init(process: std.process.Init) !Reload {
    const allocator = process.gpa;
    const path = if (process.environ_map.get("ZIDE_STYLESHEET")) |path|
        try allocator.dupe(u8, path)
    else blk: {
        const exe = try std.process.executablePathAlloc(process.io, allocator);
        defer allocator.free(exe);
        break :blk try std.fs.path.join(allocator, &.{ std.fs.path.dirname(exe) orelse ".", "layouts", "main.zss" });
    };
    return .{ .allocator = allocator, .io = process.io, .path = path };
}

pub fn deinit(self: *Reload) void {
    if (self.last_source) |source| self.allocator.free(source);
    self.allocator.free(self.path);
}

/// A directory notification is a hint. Retry read failures promptly and
/// periodically verify the bytes in case a save did not produce a signal.
pub fn due(self: *Reload, watch: *DirectoryWatch) bool {
    if (watch.poll() orelse true) return true;
    if (self.last_source == null or self.read_error != null or self.skipped >= verify_every - 1) return true;
    self.skipped += 1;
    return false;
}

fn unreadable(self: *Reload, err: anyerror) !Result {
    if (err == error.OutOfMemory) return err;
    if (self.read_error) |previous| if (previous == err) return .unchanged;
    self.read_error = err;
    return .{ .unreadable = err };
}

// Only an edited sheet needs owned storage. Keep this bounded buffer off the
// common timer stack, and compare the bytes before allocating or parsing.
pub noinline fn poll(self: *Reload, ui: *Context, targets: []const Stylesheet.Target) !Result {
    self.skipped = 0;
    var buffer: [source_limit]u8 = undefined;
    const source = std.Io.Dir.cwd().readFile(self.io, self.path, &buffer) catch |err| return self.unreadable(err);
    if (source.len == buffer.len) return self.unreadable(error.StreamTooLong);
    if (self.read_error == null) {
        if (self.last_source) |previous| {
            if (std.mem.eql(u8, previous, source)) return .unchanged;
        }
    }

    const owned = try self.allocator.dupe(u8, source);
    errdefer self.allocator.free(owned);
    var diagnostic: Stylesheet.Diagnostic = undefined;
    const result: Result = if (Stylesheet.apply(ui, targets, source, &diagnostic))
        .applied
    else |err| if (err == error.InvalidStylesheet)
        .{ .invalid = diagnostic }
    else
        return err;
    if (self.last_source) |previous| self.allocator.free(previous);
    self.last_source = owned;
    self.read_error = null;
    return result;
}

test "ZSS idle checks, identical rewrites and invalid sheets need no new backing storage" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const name = "style.zss";
    const first = "#root {background: #121315;}";
    try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = first });
    var meter = t.FailingAllocator.init(t.allocator, .{});
    const a = meter.allocator();
    var ui = try Context.init(a, .{ .axis = .vertical });
    defer ui.deinit();
    const targets = [_]Stylesheet.Target{.{ .id = Context.root, .name = "root" }};
    const full_path = try tmp.dir.realPathFileAlloc(t.io, name, t.allocator);
    defer t.allocator.free(full_path);
    var reload: Reload = .{ .allocator = a, .io = t.io, .path = try a.dupe(u8, full_path) };
    defer reload.deinit();
    try t.expect(try reload.poll(&ui, &targets) == .applied);
    const initial = meter.allocated_bytes;
    for (0..100) |_| try t.expect(try reload.poll(&ui, &targets) == .unchanged);
    try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = first });
    try t.expect(try reload.poll(&ui, &targets) == .unchanged);
    try t.expectEqual(initial, meter.allocated_bytes);

    const replacement = "#root {background: #123456;}";
    try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = replacement });
    // Simulate a missed change by starting the watch after the equal-size edit.
    var watch = DirectoryWatch.init(a, std.fs.path.dirname(full_path).?);
    defer watch.deinit();
    const watching = watch.handle != null;
    if (watching) for (1..verify_every) |_| try t.expect(!reload.due(&watch));
    try t.expect(reload.due(&watch));
    try t.expect(try reload.poll(&ui, &targets) == .applied);
    try t.expectEqualStrings(replacement, reload.last_source.?);
    try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = "#missing {}" });
    if (watch.handle) |handle| {
        const win = @import("win").api;
        try t.expect(win.WaitForSingleObject(handle, 1000) == win.WAIT_OBJECT_0);
    }
    try t.expect(reload.due(&watch));
    try t.expect(try reload.poll(&ui, &targets) == .invalid);
    const invalid = meter.allocated_bytes;
    for (0..40) |_| try t.expect(try reload.poll(&ui, &targets) == .unchanged);
    try t.expectEqual(invalid, meter.allocated_bytes);

    try tmp.dir.deleteFile(t.io, name);
    try t.expect(try reload.poll(&ui, &targets) == .unreadable);
    try t.expect(reload.due(&watch));
    try t.expect(try reload.poll(&ui, &targets) == .unchanged);
    const oversized: [source_limit]u8 = @splat(' ');
    try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = &oversized });
    try t.expectEqual(error.StreamTooLong, (try reload.poll(&ui, &targets)).unreadable);
    try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = first });
    try t.expect(try reload.poll(&ui, &targets) == .applied);
    try t.expectEqualStrings(first, reload.last_source.?);
}
