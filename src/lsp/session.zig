//! One session per workspace root and server. The UI only enqueues immutable
//! commands and consumes results. Setup, parsing and protocol I/O stay off it.
const std = @import("std");
const Memory = @import("zide_ui").Memory;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const api = @import("win").api;
const transport = @import("transport.zig");
const servers = @import("servers.zig");
const wire = @import("protocol.zig");
pub const Client = @import("client.zig");
pub const Options = servers.Options;
pub const Command = Client.Command;
pub const Result = Client.Result;
const Input = transport.Message(Command);
const Session = @This();

a: Allocator,
io: Io,
opts: Options,
arena: std.heap.ArenaAllocator.State,
wake: Io.Event = .unset,
stop: Io.Event = .unset,
done: Io.Event = .unset,
lock: Io.Mutex = .init,
handle: ?std.process.Child.Id = null,
future: ?Io.Future(void) = null,
progress: Client.Progress = .{},
inputs: transport.Mailbox(Input, 256) = .{},
spare_inputs: transport.MessagePool(Input) = .{},
results: Client.Results = .{},

pub fn start(parent: Allocator, io: Io, opts: Options) !*Session {
    const a = Memory.select(parent, .background);
    const self = try a.create(Session);
    errdefer a.destroy(self);
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const tmp = arena.allocator();
    var owned = opts;
    owned.cancel = &self.stop;
    owned.paths = try @import("settings.zig").copy(tmp, &opts.paths, opts.server);
    owned.root = try tmp.dupe(u8, opts.root);
    if (opts.workspace) |workspace| owned.workspace = try tmp.dupe(u8, workspace);
    if (opts.cache) |cache| owned.cache = try tmp.dupe(u8, cache);
    if (opts.database) |db| owned.database = try tmp.dupe(u8, db);
    self.* = .{ .a = a, .io = io, .opts = owned, .arena = arena.state };
    self.future = try io.concurrent(run, .{self});
    return self;
}

pub fn submit(self: *Session, cmd: Command) !void {
    if (self.stop.isSet() or self.done.isSet()) return error.LanguageServerStopped;
    const p = try self.spare_inputs.take(self.io, self.a);
    errdefer p.destroy();
    p.data = cmd;
    switch (cmd) {
        .update => |s| {
            p.data.update.text = try p.alloc().dupe(u8, s.text);
            p.data.update.path = try p.alloc().dupe(u8, s.path);
        },
        .request => |q| p.data.request.query = try p.alloc().dupe(u8, q.query),
        .hints => |q| p.data.hints = try q.clone(p.alloc()),
        else => {},
    }
    try self.inputs.push(self.io, p);
    self.wake.set(self.io);
}
pub fn poll(self: *Session) ?*Result {
    return self.results.pop(self.io);
}

pub fn shutdown(self: *Session) void {
    self.stop.set(self.io);
    self.wake.set(self.io);
}
pub fn destroy(self: *Session) void {
    self.shutdown();
    self.done.waitTimeout(self.io, transport.timeout(1800)) catch {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        if (self.handle) |handle| _ = api.TerminateProcess(handle, 1);
    };
    self.future.?.await(self.io);
    self.inputs.drain(self.io);
    self.spare_inputs.deinit(self.io);
    self.results.drain(self.io);
    self.arena.promote(self.a).deinit();
    self.a.destroy(self);
}

fn run(self: *Session) void {
    const temporary = Memory.bindTemporary(self.a);
    defer temporary.end();
    defer self.results.readable.set(self.io);
    defer self.done.set(self.io);
    self.loop() catch |err| {
        if (self.stop.isSet()) return;
        const p = Result.init(self.a) catch return;
        p.data = .{ .target = .{ .uid = 0, .revision = 0 }, .answer = .{ .failure = err } };
        self.results.push(self.io, p) catch p.destroy();
    };
}
fn setHandle(self: *Session, handle: ?std.process.Child.Id) void {
    self.lock.lockUncancelable(self.io);
    defer self.lock.unlock(self.io);
    self.handle = handle;
}
const Startup = struct {
    database: ?[]const u8 = null,
    tsserver: ?[]const u8 = null,
};

fn spawn(self: *Session, stable: Allocator, startup: *Startup) !std.process.Child {
    // Drop command-line, environment and compile database scratch immediately.
    var arena = std.heap.ArenaAllocator.init(Memory.select(self.a, .scratch));
    defer arena.deinit();
    const launch = try servers.prepare(arena.allocator(), self.io, self.opts);
    if (launch.database) |file| startup.database = try stable.dupe(u8, file);
    if (launch.tsserver) |file| startup.tsserver = try stable.dupe(u8, file);
    if (self.stop.isSet()) return error.Canceled;
    return std.process.spawn(self.io, .{
        .argv = launch.argv,
        .environ_map = &launch.env,
        .cwd = .{ .path = self.opts.root },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
        .create_no_window = true,
    });
}

fn loop(self: *Session) !void {
    var stable = std.heap.ArenaAllocator.init(self.a);
    defer stable.deinit();
    var startup = Startup{};
    var pipe: transport.Pipe = .{ .a = self.a, .io = self.io, .wake = &self.wake, .child = try self.spawn(stable.allocator(), &startup) };
    defer pipe.finish();
    self.setHandle(pipe.child.id);
    defer self.setHandle(null);
    try pipe.start();
    var client: Client = .{
        .a = self.a,
        .pipe = &pipe,
        .kind = self.opts.server,
        .paths = self.opts.paths,
        .out = &self.results,
        .database = startup.database,
        .tsserver = startup.tsserver,
        .progress = &self.progress,
        .root_uri = try wire.fileUri(stable.allocator(), self.opts.root),
    };
    defer client.deinit();
    const start_time = Io.Clock.awake.now(self.io).toMilliseconds();
    try client.initialize(stable.allocator());
    while (!self.stop.isSet()) {
        // Reset before checking both queues, so a racing producer always either
        // has a visible message or wakes the next wait.
        self.wake.reset();
        var work = false;
        for (0..32) |_| {
            const frame = pipe.inbox.pop(self.io) orelse break;
            const sample = Memory.probe(self.a, .background);
            defer sample.end();
            defer pipe.spare_frames.put(self.io, frame);
            try client.receive(frame);
            work = true;
        }
        if (pipe.stopped.isSet() and !work) return error.LanguageServerExited;
        if (client.ready) {
            for (0..16) |_| {
                const input = self.inputs.pop(self.io) orelse break;
                const sample = Memory.probe(self.a, .background);
                defer sample.end();
                defer self.spare_inputs.put(self.io, input);
                try client.command(input.alloc(), input.data);
                work = true;
            }
        }
        const now = Io.Clock.awake.now(self.io).toMilliseconds();
        if (!client.ready and now - start_time > 90000) return error.LanguageInitializationTimeout;
        if (client.pending) |pending| if (now - pending.started > 30000) {
            try client.cancel(stable.allocator());
            try client.fail(pending.request.target, error.LanguageRequestTimeout);
        };
        if (client.background) |pending| if (now - pending.started > 8000) {
            var temp = std.heap.ArenaAllocator.init(self.a);
            defer temp.deinit();
            try client.expireHints(temp.allocator());
        };
        if (client.inspection) |pending| if (now - pending.started > 8000) {
            var temp = std.heap.ArenaAllocator.init(self.a);
            defer temp.deinit();
            try client.cancelInspection(temp.allocator());
        };
        try client.expireSemantics(now);
        const waiting = !client.ready or client.pending != null or client.background != null or client.inspection != null or client.semantic_pending != 0;
        if (!work) self.wake.waitTimeout(self.io, if (waiting) transport.timeout(500) else .none) catch |err| if (err != error.Timeout) return err;
    }
    if (client.ready and !pipe.stopped.isSet()) try self.graceful(&client, stable.allocator());
}

fn graceful(self: *Session, client: *Client, tmp: Allocator) !void {
    try client.cancel(tmp);
    try client.cancelHints(tmp);
    try client.cancelInspection(tmp);
    try client.expireSemantics(null);
    client.sequence += 1;
    const id = client.sequence;
    const pipe = client.pipe;
    try pipe.send(tmp, .{ .jsonrpc = "2.0", .id = id, .method = "shutdown" });
    const until = Io.Clock.awake.now(self.io).toMilliseconds() + 950;
    while (!pipe.stopped.isSet() and Io.Clock.awake.now(self.io).toMilliseconds() < until) {
        self.wake.reset();
        while (pipe.inbox.pop(self.io)) |frame| {
            defer pipe.spare_frames.put(self.io, frame);
            if (wire.get(frame.data, "id")) |msg_id| {
                if (msg_id == .integer and msg_id.integer == id and wire.get(frame.data, "method") == null) {
                    try pipe.send(tmp, .{ .jsonrpc = "2.0", .method = "exit" });
                    _ = api.WaitForSingleObject(pipe.child.id.?, 500);
                    return;
                }
            }
            try client.receive(frame);
        }
        self.wake.waitTimeout(self.io, transport.timeout(75)) catch {};
    }
}
