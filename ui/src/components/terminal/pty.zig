//! A native Windows pseudoconsole. Neither pipe performs blocking I/O on
//! the UI thread. Keep this object at a stable address until both workers exit.
const std = @import("std");
const win = @import("win").api;
const Ring = @import("queue.zig").Ring;
const Pty = @This();
const Allocator = std.mem.Allocator;
const program_spec = @import("program.zig");
pub const Shell = program_spec.Kind;

console: win.HPCON = null,
process: win.HANDLE = null,
input: win.HANDLE = null,
output: win.HANDLE = null,
wake: win.HANDLE = null,
space: win.HANDLE = null,
reader: ?std.Thread = null,
writer: ?std.Thread = null,
closing: std.atomic.Value(bool) = .init(false),
closed: std.atomic.Value(bool) = .init(false),
to_shell: Ring(128 * 1024) = .{},
from_shell: Ring(256 * 1024) = .{},

fn close(handle: win.HANDLE) void {
    if (handle != null) _ = win.CloseHandle(handle);
}
fn size(cols: usize, rows: usize) win.COORD {
    return .{ .X = @intCast(cols), .Y = @intCast(rows) };
}
pub fn start(a: Allocator, shell: Shell, cwd: []const u8, cols: usize, rows: usize) !*Pty {
    const p = try a.create(Pty);
    p.* = .{};
    errdefer p.destroy(a);
    p.wake = win.CreateEventW(null, 0, 0, null) orelse return error.TerminalEvent;
    p.space = win.CreateEventW(null, 0, 0, null) orelse return error.TerminalEvent;
    var input_read: win.HANDLE = null;
    if (win.CreatePipe(&input_read, &p.input, null, 0) == 0) return error.TerminalPipe;
    defer close(input_read);
    var output_write: win.HANDLE = null;
    if (win.CreatePipe(&p.output, &output_write, null, 0) == 0) return error.TerminalPipe;
    defer close(output_write);
    p.reader = try std.Thread.spawn(.{}, readLoop, .{p});
    if (win.CreatePseudoConsole(size(cols, rows), input_read, output_write, 0, &p.console) < 0) return error.TerminalConsole;
    p.writer = try std.Thread.spawn(.{}, writeLoop, .{p});
    try p.launch(a, shell, cwd);
    return p;
}
fn launch(self: *Pty, a: Allocator, shell: Shell, cwd: []const u8) !void {
    var bytes: usize = 0;
    _ = win.InitializeProcThreadAttributeList(null, 1, 0, &bytes);
    if (bytes == 0) return error.TerminalAttributes;
    const storage = try a.alignedAlloc(u8, .@"16", bytes);
    defer a.free(storage);
    const attrs: win.LPPROC_THREAD_ATTRIBUTE_LIST = @ptrCast(storage.ptr);
    if (win.InitializeProcThreadAttributeList(attrs, 1, 0, &bytes) == 0) return error.TerminalAttributes;
    defer win.DeleteProcThreadAttributeList(attrs);
    if (win.UpdateProcThreadAttribute(attrs, 0, win.PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE, self.console, @sizeOf(win.HPCON), null, null) == 0) return error.TerminalAttributes;
    var start_info: win.STARTUPINFOEXW = .{};
    start_info.StartupInfo.cb = @sizeOf(win.STARTUPINFOEXW);
    // Explicit null handles let the attached pseudoconsole supply all three
    // streams even when the parent was started with redirected standard I/O.
    start_info.StartupInfo.dwFlags = win.STARTF_USESTDHANDLES;
    start_info.lpAttributeList = attrs;
    var system: [32768]u16 = undefined;
    const n = win.GetSystemDirectoryW(&system, system.len);
    if (n == 0 or n >= system.len) return error.TerminalShell;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const tmp = arena.allocator();
    const home = try std.unicode.utf16LeToUtf8Alloc(tmp, system[0..n]);
    const argv = try shell.arguments(tmp, home);
    const exe = argv[0];
    const cmd = try program_spec.commandLine(tmp, argv);
    const program = try std.unicode.utf8ToUtf16LeAllocZ(tmp, exe);
    const args = try std.unicode.utf8ToUtf16LeAllocZ(tmp, cmd);
    const dir = try std.unicode.utf8ToUtf16LeAllocZ(tmp, cwd);
    var info: win.PROCESS_INFORMATION = .{};
    if (win.CreateProcessW(program.ptr, args.ptr, null, null, 0, win.EXTENDED_STARTUPINFO_PRESENT, null, dir.ptr, &start_info.StartupInfo, &info) == 0) return error.TerminalLaunch;
    close(info.hThread);
    self.process = info.hProcess;
}
fn readLoop(self: *Pty) void {
    var buf: [16384]u8 = undefined;
    var n: u32 = 0;
    while (win.ReadFile(self.output, &buf, buf.len, &n, null) != 0 and n > 0) {
        // During teardown drain the output pipe until conhost releases it.
        while (!self.closing.load(.acquire) and !self.from_shell.push(buf[0..n])) {
            _ = win.WaitForSingleObject(self.space, win.INFINITE);
        }
    }
}
fn writeLoop(self: *Pty) void {
    defer self.closed.store(true, .release);
    var buf: [4096]u8 = undefined;
    while (!self.closing.load(.acquire)) {
        const n = self.to_shell.pop(&buf);
        if (n == 0) {
            _ = win.WaitForSingleObject(self.wake, win.INFINITE);
            continue;
        }
        var sent: usize = 0;
        while (sent < n and !self.closing.load(.acquire)) {
            var written: u32 = 0;
            if (win.WriteFile(self.input, buf[sent..].ptr, @intCast(n - sent), &written, null) == 0 or written == 0) return;
            sent += written;
        }
    }
}
pub fn send(self: *Pty, bytes: []const u8) !void {
    if (self.closed.load(.acquire)) return error.TerminalClosed;
    if (!self.to_shell.push(bytes)) return error.TerminalInputFull;
    _ = win.SetEvent(self.wake);
}
pub fn receive(self: *Pty, buf: []u8) usize {
    const n = self.from_shell.pop(buf);
    if (n > 0) _ = win.SetEvent(self.space);
    return n;
}
pub fn resize(self: *Pty, cols: usize, rows: usize) !void {
    if (win.ResizePseudoConsole(self.console, size(cols, rows)) < 0) return error.TerminalResize;
}
pub fn exitCode(self: *Pty) ?u32 {
    if (win.WaitForSingleObject(self.process, 0) != win.WAIT_OBJECT_0) return null;
    var rc: u32 = 0;
    _ = win.GetExitCodeProcess(self.process, &rc);
    return rc;
}
fn finish(thread: std.Thread, grace_ms: u32) void {
    // Cancelling just once can miss a worker between the last closing check
    // and its blocking WriteFile. Keep checking until the thread has exited.
    const handle = thread.getHandle();
    var grace = grace_ms;
    while (win.WaitForSingleObject(handle, grace) == win.WAIT_TIMEOUT) {
        _ = win.CancelSynchronousIo(handle);
        grace = 25;
    }
    thread.join();
}
pub fn destroy(self: *Pty, a: Allocator) void {
    self.closing.store(true, .release);
    if (self.wake != null) _ = win.SetEvent(self.wake);
    if (self.space != null) _ = win.SetEvent(self.space);
    if (self.writer) |thread| finish(thread, 1);
    close(self.input);
    if (self.console != null) win.ClosePseudoConsole(self.console);
    if (self.reader) |thread| finish(thread, 150);
    close(self.output);
    close(self.process);
    close(self.space);
    close(self.wake);
    a.destroy(self);
}
