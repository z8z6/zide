const translate = @import("../strings.zig").tr;
const std = @import("std");
const i18n = @import("zide_ui").i18n;
const columns = @import("zide_ui").columns;
const Job = @This();
const model = @import("../build/model.zig");
const Tools = @import("../build/tools.zig");
const Toolchain = @import("../toolchain.zig").Values;
const Stream = @import("../build/process.zig");
pub const Tab = enum { build, tests, run };
const Storage = @import("../storage/paths.zig");
const Channel = @import("../remote/channel.zig");
const Connection = @import("../remote/ssh.zig").Connection;
const Result = anyerror!std.process.RunResult;
remote: bool = false,
controller: Channel.Controller = .{},
allocator: std.mem.Allocator,
io: std.Io,
future: ?std.Io.Future(Result) = null,
done: std.atomic.Value(bool) = .init(false),
lines: std.ArrayList([]u8) = .empty,
scroll: usize = 0,
offset_x: f32 = 0,
longest: usize = 0,
started: u64 = 0,
success: ?bool = null,
purpose: model.Purpose = .build,
title: []const u8 = "",
stream: Stream = .{},
follow: bool = true,
cancelled: bool = false,
bytes: usize = 0,
report: @import("../build/test_report.zig") = .{},
diagnostics: @import("compiler_diagnostics.zig") = .{},

pub fn deinit(self: *Job) void {
    if (self.future) |*future| {
        self.stop();
        const outcome = future.await(self.io);
        self.future = null;
        if (outcome) |result| self.release(result) else |_| {}
    }
    self.stream.pending.deinit(self.allocator);
    self.clear();
    self.lines.deinit(self.allocator);
}
pub fn clear(self: *Job) void {
    self.diagnostics.clear(self.allocator, self.future != null);
    for (self.lines.items) |line| self.allocator.free(line);
    self.lines.clearRetainingCapacity();
    self.scroll = 0;
    self.offset_x = 0;
    self.longest = 0;
    self.follow = true;
    self.bytes = 0;
    // Clearing a live log must not detach its title or result parser.
    if (self.future != null) return;
    self.report.reset(self.allocator);
    self.success = null;
    self.cancelled = false;
    self.allocator.free(self.title);
    self.title = "";
}

pub fn log(self: *Job, text: []const u8) !void {
    try self.report.lineAdded(self.allocator, text);
    const copy = try self.allocator.dupe(u8, text);
    errdefer self.allocator.free(copy);
    if (self.lines.items.len >= 12000 or self.bytes > (8 << 20)) {
        const remove = @max(1, self.lines.items.len / 4);
        self.diagnostics.discardPrefix(self.allocator, remove);
        var removed_longest = false;
        for (self.lines.items[0..remove]) |old| {
            removed_longest = removed_longest or columns.width(old, 0) == self.longest;
            self.bytes -= old.len;
            self.allocator.free(old);
        }
        const keep = self.lines.items.len - remove;
        @memmove(self.lines.items[0..keep], self.lines.items[remove..]);
        self.lines.shrinkRetainingCapacity(keep);
        self.scroll -|= remove;
        if (removed_longest) {
            self.longest = 0;
            for (self.lines.items) |row| self.longest = @max(self.longest, columns.width(row, 0));
        }
    }
    try self.lines.ensureUnusedCapacity(self.allocator, 1);
    if (!self.remote) try self.diagnostics.add(self.allocator, self.lines.items.len, copy);
    self.lines.appendAssumeCapacity(copy);
    self.longest = @max(self.longest, columns.width(copy, 0));
    self.bytes += copy.len;
}

fn worker(self: *Job, state: std.heap.ArenaAllocator.State, cmd: model.Command, environment: std.process.Environ.Map) Result {
    defer self.done.store(true, .release);
    var env = environment;
    defer env.deinit();
    defer state.promote(self.allocator).deinit();
    try Tools.configureDrivers(self.io, &env, cmd);
    return self.stream.run(self.allocator, self.io, cmd, &env);
}

/// Freeze the invocation before handing it to the worker. The catalog may
/// be refreshed or its source workspace replaced while this process runs.
pub fn submit(self: *Job, storage: *const Storage, inherited: *const std.process.Environ.Map, tools: *const Toolchain, command: model.Command, ms: u64) !void {
    if (self.future != null) return error.BuildInProgress;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    errdefer arena.deinit();
    const cmd = try command.clone(arena.allocator());
    var env = try storage.buildEnvironment(self.allocator, inherited, cmd.cwd);
    errdefer env.deinit();
    try Tools.apply(arena.allocator(), &env, tools);
    try @import("../build/launch.zig").environment(cmd.environment, &env);
    self.clear();
    self.remote = false;
    self.stream.pending.deinit(self.allocator);
    self.stream = .{};
    self.cancelled = false;
    self.purpose = cmd.purpose;
    self.title = try self.allocator.dupe(u8, cmd.title);
    self.diagnostics.cwd = try self.allocator.dupe(u8, cmd.cwd);
    self.started = ms;
    self.done.store(false, .release);
    try self.log(try std.fmt.allocPrint(arena.allocator(), "$ {s}", .{try cmd.text(arena.allocator())}));
    try self.log(cmd.cwd);
    self.future = try self.io.concurrent(worker, .{ self, arena.state, cmd, env });
}
pub fn start(self: *Job, storage: *const Storage, inherited: *const std.process.Environ.Map, tools: *const Toolchain, root: []const u8, file: ?[]const u8, ms: u64) !void {
    const zig = @import("../toolchain.zig").first(tools.zig_executable) orelse "zig";
    try Tools.requireProgram(self.io, "zig", zig);
    return self.submit(storage, inherited, tools, .{
        .cwd = root,
        .purpose = if (file != null) .check else .build,
        .title = std.fs.path.basename(file orelse root),
        .argv = if (file) |name| &.{ zig, "ast-check", name } else &.{ zig, "build", "--summary", "all" },
    }, ms);
}
pub fn stop(self: *Job) void {
    if (self.future == null) return;
    self.cancelled = true;
    if (self.remote) self.controller.stop(self.io) else self.stream.stop(self.io);
}

/// A separate SSH channel keeps the file queue responsive during a build.
/// The owning layer joins this task before freeing the frozen connection.
pub fn startRemote(self: *Job, connection: Connection, file: ?[]const u8, ms: u64) !void {
    if (self.future != null) return error.BuildInProgress;
    self.clear();
    self.remote = true;
    self.cancelled = false;
    self.purpose = if (file != null) .check else .build;
    self.controller = .{};
    self.started = ms;
    self.done.store(false, .release);
    const name = if (file) |path| try self.allocator.dupe(u8, path) else null;
    errdefer if (name) |path| self.allocator.free(path);
    try self.log(if (file != null) "[SSH] zig ast-check" else "[SSH] zig build --summary all");
    self.future = try self.io.concurrent(remoteWorker, .{ self, connection, name });
}
pub fn stopRemote(self: *Job) void {
    if (self.remote and self.future != null) self.controller.stop(self.io);
}
fn remoteWorker(self: *Job, connection: Connection, file: ?[]u8) Result {
    defer self.done.store(true, .release);
    defer if (file) |name| self.allocator.free(name);
    var channel = try Channel.start(self.allocator, self.io, &self.controller, .task, connection, if (file) |name| .{ .check = name } else .build);
    defer channel.close();
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const raw = try channel.runTask(arena.allocator());
    const stdout = try self.allocator.dupe(u8, raw.stdout);
    errdefer self.allocator.free(stdout);
    return .{ .term = raw.term, .stdout = stdout, .stderr = try self.allocator.dupe(u8, raw.stderr) };
}
fn release(self: *Job, result: std.process.RunResult) void {
    self.allocator.free(result.stdout);
    self.allocator.free(result.stderr);
}
fn addOutput(self: *Job, bytes: []const u8) !void {
    // Stream.take publishes complete lines. Keep intentional blank lines,
    // but don't add a phantom row at the end of each batch.
    var rest = bytes;
    while (rest.len != 0) {
        const end = std.mem.findAny(u8, rest, "\r\n") orelse rest.len;
        const line = rest[0..end];
        try self.log(if (std.unicode.utf8ValidateSlice(line)) line else "[non-UTF-8 output]");
        if (end == rest.len) break;
        rest = rest[end + @as(usize, if (std.mem.startsWith(u8, rest[end..], "\r\n")) 2 else 1) ..];
    }
}

/// Join only on demand, including rows above and below the viewport.
pub fn outputText(self: *const Job, a: std.mem.Allocator) ![]u8 {
    return std.mem.join(a, "\r\n", self.lines.items);
}

test "copy output preserves blank lines, indentation and non-ASCII across batches" {
    const t = std.testing;
    var job = Job{ .allocator = t.allocator, .io = t.io };
    defer job.deinit();
    try job.addOutput("error: 类型错误\r\n\r\n   ^\n");
    try job.addOutput("note: 提示\nend");
    job.scroll = 2;
    const text = try job.outputText(t.allocator);
    defer t.allocator.free(text);
    try t.expectEqualStrings("error: 类型错误\r\n\r\n   ^\r\nnote: 提示\r\nend", text);
}
pub fn poll(self: *Job, ms: u64) !?bool {
    const future = if (self.future) |*fut| fut else return null;
    const finished = self.done.load(.acquire);
    if (!self.remote) {
        var chunk = self.stream.take(self.io);
        defer chunk.deinit(self.allocator);
        try self.addOutput(chunk.items);
    }
    if (!finished) return null;
    const result = future.await(self.io);
    self.future = null;
    self.done.store(false, .release);
    var buf: [160]u8 = undefined;
    if (self.cancelled) {
        if (result) |r| self.release(r) else |_| {}
        self.success = false;
        try self.log(translate(.stopped));
    } else if (result) |r| {
        defer self.release(r);
        self.success = r.term.success();
        try self.addOutput(r.stdout);
        try self.addOutput(r.stderr);
        const duration = ms -| self.started;
        try self.log(if (self.success.?)
            try std.fmt.bufPrint(&buf, "{s}   {d} ms", .{ translate(.done), duration })
        else if (r.term == .exited)
            try std.fmt.bufPrint(&buf, "{s}   ·   {s} {d}   ·   {d} ms", .{ translate(.failed), translate(.exit_code), r.term.exited, duration })
        else
            try std.fmt.bufPrint(&buf, "{s}   {d} ms", .{ translate(.failed), duration }));
    } else |err| {
        self.success = false;
        try self.log(try std.fmt.bufPrint(&buf, "{s}   {s}", .{ translate(.could_not_execute_command), @errorName(err) }));
    }
    try self.report.finish(self.allocator, self.success orelse false, self.cancelled);
    return self.success;
}
