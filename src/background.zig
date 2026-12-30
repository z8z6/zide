//! Shared cancellable jobs for readers, visualizations and previews.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Memory = @import("zide_ui").Memory;
const Flag = std.atomic.Value(bool);

pub const Context = struct {
    a: Allocator,
    io: std.Io,
    stop: *Flag,
    pub fn canceled(self: Context) bool {
        return self.stop.load(.acquire);
    }
};

/// An operation owns one arena for immutable inputs and results. Waiting is
/// confined to completed workers and teardown. Cancellation is cooperative.
pub fn Worker(comptime Job: type) type {
    return struct {
        const Self = @This();
        io: std.Io,
        arena: std.heap.ArenaAllocator,
        job: Job = undefined,
        future: ?std.Io.Future(anyerror!void) = null,
        done: Flag = .init(false),
        stop: Flag = .init(false),

        pub fn create(a: Allocator, io: std.Io) !*Self {
            return createFor(a, io, .background);
        }
        pub fn createFor(parent: Allocator, io: std.Io, comptime domain: Memory.Domain) !*Self {
            const a = Memory.select(parent, domain);
            const self = try a.create(Self);
            self.* = .{ .io = io, .arena = .init(a) };
            return self;
        }
        pub fn start(self: *Self) !void {
            self.future = try self.io.concurrent(run, .{self});
        }
        fn run(self: *Self) anyerror!void {
            defer self.done.store(true, .release);
            const temp = Memory.bindTemporary(self.arena.child_allocator);
            defer temp.end();
            try self.job.run(.{ .a = self.arena.allocator(), .io = self.io, .stop = &self.stop });
        }
        pub fn ready(self: *const Self) bool {
            return self.done.load(.acquire);
        }
        pub fn finish(self: *Self) !void {
            defer self.future = null;
            return self.future.?.await(self.io);
        }
        pub fn cancel(self: *Self) void {
            self.stop.store(true, .release);
        }
        pub fn destroy(self: *Self) void {
            self.cancel();
            if (self.future != null) self.finish() catch {};
            const a = self.arena.child_allocator;
            self.arena.deinit();
            a.destroy(self);
        }
    };
}
