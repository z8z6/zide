//! Each SSH child has one owner on the I/O worker. The UI may signal
//! cancellation without racing a recycled process handle or touching pipes.
const std = @import("std");
const ssh = @import("ssh.zig");
const win = @import("win").api;
const Channel = @This();
const Allocator = std.mem.Allocator;

pub const Kind = enum { files, agent, language, task };
pub const Controller = struct {
    mutex: std.Io.Mutex = .init,
    stopped: bool = false,
    handles: [4]?std.process.Child.Id = @splat(null),

    /// A slow optional language query must never disconnect SFTP or the agent.
    pub fn stopLanguage(self: *Controller, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.handles[@backingInt(Kind.language)]) |handle| _ = win.TerminateProcess(handle, 1);
    }

    pub fn stop(self: *Controller, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.stopped = true;
        for (self.handles) |h| if (h) |handle| {
            _ = win.TerminateProcess(handle, 1);
        };
    }

    fn attach(self: *Controller, io: std.Io, kind: Kind, handle: std.process.Child.Id) !void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.stopped) return error.Canceled;
        const slot = &self.handles[@backingInt(kind)];
        std.debug.assert(slot.* == null);
        slot.* = handle;
    }

    fn detach(self: *Controller, io: std.Io, kind: Kind) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.handles[@backingInt(kind)] = null;
    }
};

io: std.Io,
controller: *Controller,
kind: Kind,
child: std.process.Child,

pub fn start(a: Allocator, io: std.Io, controller: *Controller, kind: Kind, connection: ssh.Connection, op: ssh.Operation) !Channel {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const args = try connection.argv(arena.allocator(), op);
    var child = try std.process.spawn(io, .{ .argv = args, .create_no_window = true, .cwd = .{ .path = connection.tools.cwd }, .stdin = if (kind == .task) .ignore else .pipe, .stdout = .pipe, .stderr = if (kind == .task) .pipe else .ignore });
    errdefer child.kill(io);
    try controller.attach(io, kind, child.id.?);
    return .{ .io = io, .controller = controller, .kind = kind, .child = child };
}

pub fn alive(self: *const Channel) bool {
    const id = self.child.id orelse return false;
    return win.WaitForSingleObject(id, 0) == win.WAIT_TIMEOUT;
}

pub fn close(self: *Channel) void {
    self.controller.detach(self.io, self.kind);
    self.child.kill(self.io);
}

pub fn exact(self: *Channel, buf: []u8) !void {
    var offset: usize = 0;
    while (offset < buf.len) {
        const size = self.child.stdout.?.readStreaming(self.io, &.{buf[offset..]}) catch return error.RemoteDisconnected;
        if (size == 0) return error.RemoteDisconnected;
        offset += size;
    }
}

pub fn write(self: *Channel, data: []const u8) !void {
    self.child.stdin.?.writeStreamingAll(self.io, data) catch return error.RemoteDisconnected;
}

pub fn runTask(self: *Channel, arena: Allocator) !std.process.RunResult {
    var buffers: std.Io.File.MultiReader.Buffer(2) = undefined;
    var multi: std.Io.File.MultiReader = undefined;
    multi.init(arena, self.io, buffers.toStreams(), &.{ self.child.stdout.?, self.child.stderr.? });
    defer multi.deinit();
    const out = multi.reader(0);
    const err = multi.reader(1);
    while (multi.fill(4096, .none)) |_| {
        if (out.buffered().len > 512 * 1024 or err.buffered().len > 512 * 1024) return error.StreamTooLong;
    } else |e| if (e != error.EndOfStream) return e;
    try multi.checkAnyError();
    self.controller.detach(self.io, self.kind);
    const term = try self.child.wait(self.io);
    return .{ .term = term, .stdout = try multi.toOwnedSlice(0), .stderr = try multi.toOwnedSlice(1) };
}
