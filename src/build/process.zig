//! One local process per output channel. Read both pipes continuously even
//! while the panel is closed. Swap only complete UTF-8 lines into the UI.
const std = @import("std");
const m = @import("model.zig");
const Io = std.Io;
const A = m.Allocator;
const Stream = @This();
const Handle = std.process.Child.Id;
extern "kernel32" fn CreateJobObjectW(sa: ?*anyopaque, name: ?[*:0]const u16) callconv(.winapi) ?Handle;
extern "kernel32" fn AssignProcessToJobObject(job: Handle, process: Handle) callconv(.winapi) i32;
extern "kernel32" fn TerminateJobObject(job: Handle, code: u32) callconv(.winapi) i32;
extern "kernel32" fn GetCurrentProcess() callconv(.winapi) Handle;
extern "kernel32" fn DuplicateHandle(source: Handle, handle: Handle, target: Handle, out: *Handle, access: u32, inherit: i32, options: u32) callconv(.winapi) i32;
extern "kernel32" fn TerminateProcess(process: Handle, code: u32) callconv(.winapi) i32;
extern "kernel32" fn CloseHandle(h: Handle) callconv(.winapi) i32;

lock: Io.Mutex = .init,
group: ?Handle = null,
process: ?Handle = null,
stopped: bool = false,
pending: std.ArrayList(u8) = .empty,

pub fn stop(self: *Stream, io: Io) void {
    self.lock.lockUncancelable(io);
    defer self.lock.unlock(io);
    self.stopped = true;
    if (self.group) |job| {
        _ = TerminateJobObject(job, 1);
    } else if (self.process) |handle| _ = TerminateProcess(handle, 1);
}
fn attach(self: *Stream, io: Io, handle: Handle) !void {
    self.lock.lockUncancelable(io);
    defer self.lock.unlock(io);
    if (self.stopped) return error.Canceled;
    if (CreateJobObjectW(null, null)) |job| {
        if (AssignProcessToJobObject(job, handle) != 0) {
            self.group = job;
            return;
        }
        _ = CloseHandle(job);
    }
    // Some hosts disallow nested jobs. Own a separate handle in that case:
    // child.wait may close and recycle its handle before detach gets the lock.
    const current = GetCurrentProcess();
    var duplicate: Handle = undefined;
    const process_terminate = 0x0001;
    if (DuplicateHandle(current, handle, current, &duplicate, process_terminate, 0, 0) == 0) return error.CannotTrackChild;
    self.process = duplicate;
}
fn detach(self: *Stream, io: Io) void {
    self.lock.lockUncancelable(io);
    defer self.lock.unlock(io);
    if (self.process) |h| _ = CloseHandle(h);
    self.process = null;
    if (self.group) |h| _ = CloseHandle(h);
    self.group = null;
}
pub fn take(self: *Stream, io: Io) std.ArrayList(u8) {
    self.lock.lockUncancelable(io);
    defer self.lock.unlock(io);
    const result = self.pending;
    self.pending = .empty;
    return result;
}
fn publish(self: *Stream, a: A, io: Io, reader: *Io.Reader, end: bool) !void {
    const buf = reader.buffered();
    if (buf.len == 0) return;
    const len = if (end) buf.len else if (std.mem.findLastAny(u8, buf, "\r\n")) |i| i + 1 else if (buf.len > 64 << 10) buf.len else return;
    self.lock.lockUncancelable(io);
    defer self.lock.unlock(io);
    // A program dumping unbounded output must not starve the render loop.
    if (self.pending.items.len > 2 << 20) {
        self.pending.clearRetainingCapacity();
        try self.pending.appendSlice(a, "…\n");
    }
    try self.pending.appendSlice(a, buf[0..len]);
    if (buf[len - 1] != '\n') try self.pending.append(a, '\n');
    reader.toss(len);
}

pub fn run(self: *Stream, a: A, io: Io, cmd: m.Command, env: *const std.process.Environ.Map) !std.process.RunResult {
    var child = try std.process.spawn(io, .{
        .argv = cmd.argv,
        .cwd = .{ .path = cmd.cwd },
        .environ_map = env,
        .create_no_window = true,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io);
    try self.attach(io, child.id.?);
    errdefer self.detach(io);
    var storage: Io.File.MultiReader.Buffer(2) = undefined;
    var streams: Io.File.MultiReader = undefined;
    streams.init(a, io, storage.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer streams.deinit();
    while (streams.fill(8192, .none)) |_| {
        for (0..2) |i| try self.publish(a, io, streams.reader(i), false);
    } else |err| if (err != error.EndOfStream) return err;
    try streams.checkAnyError();
    for (0..2) |i| try self.publish(a, io, streams.reader(i), true);
    // Keep ownership of the job until the process has exited, including
    // programs that deliberately close stdout and keep running.
    const term = try child.wait(io);
    self.detach(io);
    return .{ .term = term, .stdout = &.{}, .stderr = &.{} };
}
