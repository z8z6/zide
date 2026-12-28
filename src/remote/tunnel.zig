//! Explicit per-layer SSH forwards. Listeners always request loopback.
//! One process per rule lets users stop a port without closing the workspace.
const std = @import("std");
const win = @import("win").api;
const ssh = @import("ssh.zig");
const Forward = @import("profile.zig").Forward;
const Tunnel = @This();
const Allocator = std.mem.Allocator;

pub const State = enum { off, starting, running, failed };
child: ?std.process.Child = null,
state: State = .off,
started: u64 = 0,

pub fn start(self: *Tunnel, a: Allocator, io: std.Io, c: ssh.Connection, rule: Forward) !void {
    if (self.child != null) return error.TunnelRunning;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const args = try c.argv(arena.allocator(), .{ .forward = rule });
    self.child = try std.process.spawn(io, .{ .argv = args, .cwd = .{ .path = c.tools.cwd }, .create_no_window = true, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    self.state = .starting;
    self.started = win.GetTickCount64();
}

pub fn stop(self: *Tunnel, io: std.Io) void {
    if (self.child) |*child| child.kill(io);
    self.* = .{};
}

pub fn poll(self: *Tunnel, io: std.Io) bool {
    const child = if (self.child) |*child| child else return false;
    if (win.WaitForSingleObject(child.id.?, 0) != win.WAIT_TIMEOUT) {
        self.stop(io);
        self.state = .failed;
        return true;
    }
    // Running describes the SSH process; the target may still be offline.
    if (self.state == .starting and win.GetTickCount64() -| self.started >= 1200) {
        self.state = .running;
        return true;
    }
    return false;
}
