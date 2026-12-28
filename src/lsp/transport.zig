//! A single owner writes the child pipe. A concurrent blocking reader drains
//! notifications even when no request is pending. No GUI thread reads a pipe.
const std = @import("std");
const api = @import("win").api;
const wire = @import("protocol.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;

pub fn timeout(ms: i64) Io.Timeout {
    return .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } };
}

/// Messages own an arena so a parsed response can cross threads without
/// copying JSON strings. The receiver owns it after a successful push.
pub fn Message(comptime Payload: type) type {
    return struct {
        const Self = @This();
        arena: std.heap.ArenaAllocator,
        data: Payload,
        pub fn init(a: Allocator) !*Self {
            const p = try a.create(Self);
            p.* = .{ .arena = .init(a), .data = undefined };
            return p;
        }
        pub fn alloc(self: *Self) Allocator {
            return self.arena.allocator();
        }
        pub fn destroy(self: *Self) void {
            const a = self.arena.child_allocator;
            self.arena.deinit();
            a.destroy(self);
        }
    };
}

pub fn Mailbox(comptime Item: type, comptime capacity: usize) type {
    return struct {
        const Self = @This();
        lock: Io.Mutex = .init,
        readable: Io.Event = .unset,
        queue: [capacity]*Item = undefined,
        first: usize = 0,
        len: usize = 0,

        pub fn push(self: *Self, io: Io, p: *Item) !void {
            self.lock.lockUncancelable(io);
            defer self.lock.unlock(io);
            if (self.len == capacity) return error.LanguageQueueFull;
            self.queue[(self.first + self.len) % capacity] = p;
            self.len += 1;
            if (self.len == 1) self.readable.set(io);
        }
        pub fn pop(self: *Self, io: Io) ?*Item {
            self.lock.lockUncancelable(io);
            defer self.lock.unlock(io);
            if (self.len == 0) return null;
            const p = self.queue[self.first];
            self.len -= 1;
            if (self.len == 0) self.readable.reset();
            self.first = (self.first + 1) % capacity;
            return p;
        }
        pub fn drain(self: *Self, io: Io) void {
            while (self.pop(io)) |item| item.destroy();
        }
    };
}

pub const Frame = Message(Value);
pub const Pipe = struct {
    a: Allocator,
    io: Io,
    wake: *Io.Event,
    inbox: Mailbox(Frame, 256) = .{},
    stopped: Io.Event = .unset,
    child: std.process.Child,
    reader: ?Io.Future(anyerror!void) = null,

    pub fn start(self: *Pipe) !void {
        self.reader = try self.io.concurrent(readLoop, .{self});
    }
    fn readLoop(self: *Pipe) anyerror!void {
        defer self.wake.set(self.io);
        defer self.stopped.set(self.io);
        var buf: [32768]u8 = undefined;
        var stream = self.child.stdout.?.readerStreaming(self.io, &buf);
        while (true) {
            const p = try Frame.init(self.a);
            errdefer p.destroy();
            p.data = try wire.receive(&stream.interface, p.alloc());
            try self.inbox.push(self.io, p);
            self.wake.set(self.io);
        }
    }
    pub fn finish(self: *Pipe) void {
        if (self.reader) |*reader| {
            // On failed initialization or a hung server, force EOF before
            // joining the reader. Never close a handle another task is using.
            if (!self.stopped.isSet()) _ = api.TerminateProcess(self.child.id.?, 1);
            reader.await(self.io) catch {};
        }
        self.child.kill(self.io);
        self.inbox.drain(self.io);
    }
    pub fn send(self: *Pipe, a: Allocator, body: anytype) !void {
        const bytes = try std.json.Stringify.valueAlloc(a, body, .{});
        try self.sendBytes(bytes);
    }

    /// LSP and the Debug Adapter Protocol share Content-Length framing.
    /// The single writer may also drain pre-serialized requests from a queue.
    pub fn sendBytes(self: *Pipe, bytes: []const u8) !void {
        var buf: [64]u8 = undefined;
        const header = try std.fmt.bufPrint(&buf, "Content-Length: {d}\r\n\r\n", .{bytes.len});
        try self.child.stdin.?.writeStreamingAll(self.io, header);
        try self.child.stdin.?.writeStreamingAll(self.io, bytes);
    }

    pub fn notify(self: *Pipe, a: Allocator, method: []const u8, params: anytype) !void {
        try self.send(a, .{ .jsonrpc = "2.0", .method = method, .params = params });
    }
    pub fn request(self: *Pipe, a: Allocator, id: i64, method: []const u8, params: anytype) !void {
        try self.send(a, .{ .jsonrpc = "2.0", .id = id, .method = method, .params = params });
    }
};
