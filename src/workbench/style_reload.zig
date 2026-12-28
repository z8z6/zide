const std = @import("std");
const Context = @import("zide_ui").Context;
const Stylesheet = @import("zide_ui").Style;

const Reload = @This();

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

pub fn poll(self: *Reload, ui: *Context, targets: []const Stylesheet.Target) !Result {
    const source = std.Io.Dir.cwd().readFileAlloc(self.io, self.path, self.allocator, .limited(64 * 1024)) catch |err| {
        if (err == error.OutOfMemory) return err;
        if (self.read_error) |previous| {
            if (previous == @as(anyerror, err)) return .unchanged;
        }
        self.read_error = err;
        return .{ .unreadable = err };
    };
    errdefer self.allocator.free(source);
    if (self.read_error == null) {
        if (self.last_source) |previous| {
            if (std.mem.eql(u8, previous, source)) {
                self.allocator.free(source);
                return .unchanged;
            }
        }
    }

    var diagnostic: Stylesheet.Diagnostic = undefined;
    const result: Result = if (Stylesheet.apply(ui, targets, source, &diagnostic))
        .applied
    else |err| if (err == error.InvalidStylesheet)
        .{ .invalid = diagnostic }
    else
        return err;
    if (self.last_source) |previous| self.allocator.free(previous);
    self.last_source = source;
    self.read_error = null;
    return result;
}
