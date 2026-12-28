//! Only the two I/O tasks touch LLDB's pipes. The window thread owns the
//! session, serializes small requests and consumes a bounded batch per tick.
const std = @import("std");
const transport = @import("../lsp/transport.zig");
const api = @import("win").api;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const path = std.fs.path;
const Env = std.process.Environ.Map;
const Adapter = @This();
const Bytes = transport.Message([]const u8);
const Outbox = transport.Mailbox(Bytes, 128);

pipe: transport.Pipe,
wake: Io.Event = .unset,
outbox: Outbox = .{},
writer: ?Io.Future(anyerror!void) = null,
failed: Io.Event = .unset,
closing: Io.Event = .unset,

fn exists(io: Io, file: []const u8) bool {
    const stat = Io.Dir.cwd().statFile(io, file, .{}) catch return false;
    return stat.kind == .file;
}

/// Only use the installation or explicit, absolute tool paths. Never search
/// the project for a debugger or let an opened workspace choose the adapter.
pub fn executable(a: Allocator, io: Io, env: *const Env) ![]const u8 {
    if (env.get("ZIDE_LLDB_DAP")) |file| {
        if (!path.isAbsolute(file) or !exists(io, file)) return error.InvalidLldbPath;
        return file;
    }
    const dir = try std.process.executableDirPathAlloc(io, a);
    const root = if (std.ascii.eqlIgnoreCase(path.basename(dir), "bin") and
        std.ascii.eqlIgnoreCase(path.basename(path.dirname(dir) orelse ""), "zig-out"))
        try path.resolveAlloc(a, &.{ dir, "..", ".." })
    else
        dir;
    const local = try path.join(a, &.{ root, "tools", "lldb", "bin", "lldb-dap.exe" });
    if (exists(io, local)) return local;
    var paths = std.mem.tokenizeScalar(u8, env.get("PATH") orelse "", ';');
    while (paths.next()) |entry| {
        const base = std.mem.trim(u8, entry, "\" ");
        if (!path.isAbsolute(base)) continue;
        const file = try path.join(a, &.{ base, "lldb-dap.exe" });
        if (exists(io, file)) return file;
    }
    return error.LldbNotFound;
}

pub fn start(a: Allocator, io: Io, env: *const Env) !*Adapter {
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const exe = try executable(scratch.allocator(), io, env);
    const adapter = try a.create(Adapter);
    errdefer a.destroy(adapter);
    adapter.* = .{ .pipe = .{
        .a = a,
        .io = io,
        .wake = &adapter.wake,
        .child = try std.process.spawn(io, .{
            .argv = &.{exe},
            .environ_map = env,
            .cwd = .{ .path = path.dirname(exe).? },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
            .create_no_window = true,
        }),
    } };
    errdefer adapter.pipe.finish();
    try adapter.pipe.start();
    adapter.writer = try io.concurrent(writeLoop, .{adapter});
    return adapter;
}

fn writeLoop(self: *Adapter) anyerror!void {
    const io = self.pipe.io;
    errdefer self.failed.set(io);
    while (!self.closing.isSet()) {
        try self.outbox.readable.wait(io);
        if (self.closing.isSet()) return;
        while (self.outbox.pop(io)) |p| {
            defer p.destroy();
            try self.pipe.sendBytes(p.data);
        }
    }
}

pub fn send(self: *Adapter, request: anytype) !void {
    const p = try Bytes.init(self.pipe.a);
    errdefer p.destroy();
    p.data = try std.json.Stringify.valueAlloc(p.alloc(), request, .{});
    try self.outbox.push(self.pipe.io, p);
}

pub fn pop(self: *Adapter) ?*transport.Frame {
    return self.pipe.inbox.pop(self.pipe.io);
}

pub fn stopped(self: *Adapter) bool {
    return self.pipe.stopped.isSet() or self.failed.isSet();
}

pub fn finish(self: *Adapter, grace_ms: i64) void {
    const io = self.pipe.io;
    const a = self.pipe.a;
    if (grace_ms > 0) self.pipe.stopped.waitTimeout(io, transport.timeout(grace_ms)) catch {};
    self.closing.set(io);
    self.outbox.readable.set(io);
    // Break a blocked write before joining either I/O task.
    if (!self.pipe.stopped.isSet() or self.failed.isSet()) _ = api.TerminateProcess(self.pipe.child.id.?, 1);
    if (self.writer) |*writer| writer.await(io) catch {};
    self.pipe.finish();
    self.outbox.drain(io);
    a.destroy(self);
}
