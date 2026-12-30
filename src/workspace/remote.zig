//! A layer owns one ordered remote file queue and one long-lived file
//! channel. Request inputs are copied before leaving the UI thread. Only
//! the UI mounts completed data into documents and the visible file tree.
const std = @import("std");
const ssh = @import("../remote/ssh.zig");
const Channel = @import("../remote/channel.zig");
const Sftp = @import("../remote/sftp.zig");
const Agent = @import("../remote/agent.zig");
const files = @import("../remote/files.zig");
const lsp = @import("../remote/lsp.zig");
const Tokens = @import("../lsp/semantic_tokens.zig");
const SemanticView = @import("../lsp/semantic_view.zig");
const Tunnel = @import("../remote/tunnel.zig");
const Forward = @import("../remote/profile.zig").Forward;
const Stats = @import("../agent/protocol.zig").Stats;
const Allocator = std.mem.Allocator;
const Remote = @This();
const win = @import("win").api;

pub const State = enum { connecting, online, retrying, offline };
pub const Location = union(enum) {
    start,
    match: struct { row: usize, col: usize, from_buffer: bool = false },
    definition: lsp.Position,
    replay: struct { ticket: u64, forward: bool },
};
pub const Open = struct {
    path: []const u8,
    location: Location = .start,
    origin: ?struct { uid: u64, revision: u64, offset: usize } = null,

    /// Never let a delayed code lookup or a superseded history request
    /// redirect new input. Ordinary file opens tolerate moving the caret.
    pub fn matches(self: Open, doc: *const @import("../editor/document.zig"), pending: ?u64) bool {
        if (self.location == .replay and pending != self.location.replay.ticket) return false;
        const origin = self.origin orelse return true;
        return doc.uid == origin.uid and doc.revision == origin.revision and
            (self.location == .start or doc.caret.pos == origin.offset);
    }
};
pub const Save = struct { uid: u64, revision: u64, path: []const u8, original: ?[]const u8, data: []const u8 };
pub const Query = struct { uid: u64, doc: lsp.Query, definition: bool };
pub const Request = union(enum) {
    index: enum { connect, refresh, watch },
    open: Open,
    save: Save,
    rename: struct { from: []const u8, to: []const u8 },
    delete: []const u8,
    mkdir: []const u8,
    search: []const u8,
    language: Query,
    semantic: struct { uid: u64, revision: u64, range: ?@import("../lsp/protocol.zig").Range },
    stats,

    fn clone(self: Request, a: Allocator) !Request {
        var owned = self;
        switch (owned) {
            .open => |*q| q.path = try a.dupe(u8, q.path),
            .save => |*q| {
                q.path = try a.dupe(u8, q.path);
                if (q.original) |orig| q.original = try a.dupe(u8, orig);
                q.data = try a.dupe(u8, q.data);
            },
            .rename => |*q| {
                q.from = try a.dupe(u8, q.from);
                q.to = try a.dupe(u8, q.to);
            },
            .language => |*q| {
                q.doc.path = try a.dupe(u8, q.doc.path);
                q.doc.text = try a.dupe(u8, q.doc.text);
            },
            .delete, .mkdir, .search => |*s| s.* = try a.dupe(u8, s.*),
            else => {},
        }
        return owned;
    }
    pub fn mutating(self: Request) bool {
        return switch (self) {
            .save, .rename, .delete, .mkdir => true,
            else => false,
        };
    }

    fn periodic(self: Request) bool {
        return self == .stats or (self == .index and self.index == .watch);
    }
};
const Result = union(enum) { tree: files.Tree, text: []const u8, saved, search: files.Results, language: lsp.Answer, semantic: ?Tokens.Result, stats: Stats, unchanged };
pub const Task = struct {
    arena: std.heap.ArenaAllocator,
    request: Request,
    result: anyerror!Result = undefined,
    done: std.atomic.Value(bool) = .init(false),
    started: u64 = 0,
    elapsed: u64 = 0,
    stats: ?Stats = null,
    pub fn destroy(self: *Task, a: Allocator) void {
        self.arena.deinit();
        a.destroy(self);
    }
};

// Only one poll runs at a time. Recycle its JSON scratch after the UI has
// consumed the result. Search, language and file results may outlive the job.
const PollStorage = struct {
    spare: ?*Task = null,

    fn take(self: *PollStorage, a: Allocator, req: Request) !*Task {
        if (req.periodic()) {
            if (self.spare) |job| {
                self.spare = null;
                const arena = job.arena;
                job.* = .{ .arena = arena, .request = req };
                return job;
            }
        }
        const job = try a.create(Task);
        job.* = .{ .arena = .init(@import("zide_ui").Memory.select(a, .background)), .request = undefined };
        errdefer job.destroy(a);
        job.request = try req.clone(job.arena.allocator());
        return job;
    }

    fn put(self: *PollStorage, a: Allocator, job: *Task) void {
        if (job.request.periodic() and self.spare == null and job.arena.queryCapacity() <= 32 * 1024 and job.arena.reset(.retain_capacity)) {
            self.spare = job;
        } else job.destroy(a);
    }

    fn deinit(self: *PollStorage, a: Allocator) void {
        if (self.spare) |job| job.destroy(a);
        self.spare = null;
    }
};

const Backend = union(enum) {
    sftp: *Sftp,
    agent: *Agent,
    fn destroy(self: Backend) void {
        switch (self) {
            inline else => |client| client.destroy(),
        }
    }
};

a: Allocator,
io: std.Io,
arena: std.heap.ArenaAllocator.State,
connection: ssh.Connection,
state: State = .connecting,
failure: ?anyerror = null,
latency_ms: u64 = 0,
last_stats: ?Stats = null,
cpu: ?f32 = null,
next_sample: u64 = 0,
next_scan: u64 = 0,
retry_after: u64 = 0,
retries: u8 = 0,
rules: []const Forward,
tunnels: [32]Tunnel = @splat(.{}),
queue: [8]*Task = undefined,
poll_storage: PollStorage = .{},
len: usize = 0,
future: ?std.Io.Future(void) = null,
canceled: bool = false,
timed_out: bool = false,
discarded_write: bool = false,
highlight: ?struct { uid: u64, revision: u64, modes: Tokens.Modes, window: SemanticView = .{} } = null,
// Worker-only state. The controller is the single cancellation boundary.
controller: Channel.Controller = .{},
backend: ?Backend = null,
language: ?*lsp = null,

pub fn create(a: Allocator, io: std.Io, connection: ssh.Connection) !*Remote {
    const self = try a.create(Remote);
    errdefer a.destroy(self);
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const frozen = try connection.copy(arena.allocator());
    try frozen.profile.validate();
    if (frozen.profile.workspace == null) return error.MissingRemoteRoot;
    self.* = .{ .a = a, .io = io, .arena = arena.state, .connection = frozen, .rules = frozen.profile.forwards };
    try self.submit(.{ .index = .connect });
    return self;
}

/// Session-only rules use the same validation and lifetime as the profile.
/// Existing forwards retain their array indices when a rule is appended.
pub fn addForward(self: *Remote, rule: Forward) !void {
    try rule.validate();
    if (self.rules.len >= self.tunnels.len) return error.InvalidTunnel;
    for (self.rules) |other| {
        if (other.port == rule.port and (other.type == .remote) == (rule.type == .remote)) return error.DuplicateTunnel;
    }
    var arena = self.arena.promote(self.a);
    defer self.arena = arena.state;
    var saved = rule;
    saved.host = try arena.allocator().dupe(u8, rule.host);
    self.rules = try std.mem.concat(arena.allocator(), Forward, &.{ self.rules, &.{saved} });
}
pub fn destroy(self: *Remote) void {
    self.controller.stop(self.io);
    if (self.future) |*future| future.await(self.io);
    self.closeChannels();
    for (self.queue[0..self.len]) |job| job.destroy(self.a);
    for (&self.tunnels) |*tunnel| tunnel.stop(self.io);
    self.arena.promote(self.a).deinit();
    self.a.destroy(self);
}
fn closeChannels(self: *Remote) void {
    self.poll_storage.deinit(self.a);
    self.highlight = null;
    if (self.language) |item| item.destroy();
    self.language = null;
    if (self.backend) |backend| backend.destroy();
    self.backend = null;
    self.last_stats = null;
    self.cpu = null;
    self.latency_ms = 0;
}

pub fn disconnect(self: *Remote) !void {
    if (self.writing()) return error.RemoteSavePending;
    self.controller.stop(self.io);
    for (&self.tunnels) |*tunnel| tunnel.stop(self.io);
    self.discardPending();
    if (self.future == null) self.closeChannels() else self.canceled = true;
    self.state = .offline;
    self.last_stats = null;
    self.cpu = null;
    self.latency_ms = 0;
    self.failure = null;
    self.retry_after = 0;
}
pub fn reconnect(self: *Remote) !void {
    if (self.len != 0) return error.RemoteBusy;
    self.closeChannels();
    self.controller = .{};
    self.state = .connecting;
    self.discarded_write = false;
    self.failure = null;
    self.retry_after = 0;
    self.retries = 0;
    try self.submit(.{ .index = .connect });
}
fn discardPending(self: *Remote) void {
    const keep: usize = @intFromBool(self.future != null);
    for (self.queue[keep..self.len]) |item| item.destroy(self.a);
    self.len = keep;
}
pub fn writing(self: *const Remote) bool {
    for (self.queue[0..self.len]) |item| if (item.request.mutating()) return true;
    return false;
}
pub fn saving(self: *const Remote, uid: u64) bool {
    for (self.queue[0..self.len]) |item| if (item.request == .save and item.request.save.uid == uid) return true;
    return false;
}
pub fn active(self: *const Remote) ?Request {
    if (self.len == 0) return null;
    return self.queue[0].request;
}

/// SSH language service is opt-in. Only request colors for the exact version
/// already synchronized by a user action, and let all other work go first.
pub fn highlightVisible(self: *Remote, doc: *const @import("../editor/document.zig"), first: usize, last: usize, now: u64) !void {
    const h = if (self.highlight) |*active_doc| active_doc else return;
    if (self.state != .online or self.len != 0 or h.uid != doc.uid or h.revision != doc.revision) return;
    if (!h.window.needsRequest(doc, h.modes, first, last, now)) return;
    try self.submit(.{ .semantic = .{ .uid = h.uid, .revision = h.revision, .range = h.window.range(doc) } });
    h.window.submitted(1); // The SSH queue has only one job in flight.
}

pub fn submit(self: *Remote, req: Request) !void {
    if (self.canceled or self.timed_out) return error.RemoteBusy;
    if (self.state == .offline or self.state == .retrying) return error.RemoteOffline;
    if (req.mutating() and self.state != .online) return error.RemoteBusy;
    if (self.len == self.queue.len) return error.RemoteBusy;
    if (req == .save and self.saving(req.save.uid)) return error.RemoteSavePending;
    const job = try self.poll_storage.take(self.a, req);
    errdefer job.destroy(self.a);
    self.queue[self.len] = job;
    self.len += 1;
    errdefer self.len -= 1;
    if (self.len == 1) try self.launch();
}

pub fn release(self: *Remote, task: *Task) void {
    if (self.state == .online) self.poll_storage.put(self.a, task) else task.destroy(self.a);
}

fn launch(self: *Remote) !void {
    const task = self.queue[0];
    task.started = win.GetTickCount64();
    self.future = try self.io.concurrent(worker, .{ self, task });
}
fn worker(self: *Remote, task: *Task) void {
    defer task.done.store(true, .release);
    const temporary = @import("zide_ui").Memory.bindTemporary(self.a);
    defer temporary.end();
    const start = std.Io.Clock.awake.now(self.io);
    task.result = self.execute(task);
    const ns = start.durationTo(std.Io.Clock.awake.now(self.io)).toNanoseconds();
    task.elapsed = @intCast(@divTrunc(@max(0, ns) + 999999, 1000000));
}
fn execute(self: *Remote, task: *Task) !Result {
    const req = task.request;
    const a = task.arena.allocator();
    if (req == .semantic) {
        const language = self.language orelse return .{ .semantic = null };
        const tokens = language.highlight(a, req.semantic.range) catch {
            language.destroy();
            self.language = null;
            return .{ .semantic = null };
        };
        return .{ .semantic = tokens };
    }
    if (req == .language) {
        if (self.language == null) self.language = try lsp.create(self.a, self.io, &self.controller, self.connection);
        const query = req.language;
        const answer = self.language.?.query(a, query.doc, query.definition) catch |err| {
            self.language.?.destroy();
            self.language = null;
            return err;
        };
        return .{ .language = answer };
    }
    if (self.backend == null) {
        self.backend = switch (self.connection.profile.mode) {
            .sftp => .{ .sftp = try Sftp.create(self.a, self.io, &self.controller, self.connection) },
            .agent => .{ .agent = try Agent.create(self.a, self.io, &self.controller, self.connection) },
        };
    }
    switch (self.backend.?) {
        inline else => |client, mode| {
            switch (req) {
                .index => |why| {
                    if (mode == .agent) {
                        const tree = try client.scan(a);
                        task.stats = client.stats;
                        if (why == .watch and client.last_delta == 0) return .unchanged;
                        return .{ .tree = tree };
                    }
                    return .{ .tree = try files.Walker.scan(a, client) };
                },
                .open => |q| return .{ .text = try client.read(a, q.path) },
                .save => |q| try client.save(a, q.path, q.original, q.data),
                .rename => |q| try client.rename(a, q.from, q.to),
                .delete => |file| try client.delete(a, file),
                .mkdir => |dir| try client.mkdir(a, dir),
                .search => |query| {
                    if (mode == .agent) return .{ .search = try client.search(a, query) };
                    const tree = try files.Walker.scan(a, client);
                    var results = try files.search(a, self.a, client, tree.items, query);
                    results.truncated = results.truncated or tree.truncated;
                    return .{ .search = results };
                },
                .stats => if (mode == .agent) return .{ .stats = try client.sample(a) } else return error.AgentRequired,
                .language, .semantic => unreachable,
            }
        },
    }
    return .saved;
}

fn updateStats(self: *Remote, stats: Stats) void {
    if (self.last_stats) |prior| self.cpu = stats.cpu(prior);
    self.last_stats = stats;
}

fn failed(self: *Remote, err: anyerror, now: u64) void {
    self.closeChannels();
    self.discarded_write = self.writing();
    self.discardPending();
    self.failure = err;
    self.controller = .{};
    if (self.retries >= 4 or (err != error.RemoteDisconnected and err != error.RemoteTimeout)) {
        self.state = .offline;
        self.retry_after = 0;
        return;
    }
    self.state = .retrying;
    self.retry_after = now + (@as(u64, 1500) << @intCast(self.retries));
    self.retries += 1;
}

/// Hand off exactly one finished result. The caller consumes it before
/// poll is called again, so a borrowed agent baseline cannot be replaced.
pub fn poll(self: *Remote, now: u64) !?*Task {
    if (self.future) |*fut| {
        const task = self.queue[0];
        if (!task.done.load(.acquire)) {
            const timeout: u64 = switch (task.request) {
                .search, .index => 180000,
                .language => 45000,
                .semantic => if (self.len > 1) 1500 else 8000,
                else => 60000,
            };
            if (!self.canceled and !self.timed_out and now -| task.started > timeout) {
                if (task.request == .semantic) self.controller.stopLanguage(self.io) else self.controller.stop(self.io);
                self.timed_out = true;
            }
            return null;
        }
        fut.await(self.io);
        self.future = null;
        self.len -= 1;
        std.mem.copyForwards(*Task, self.queue[0..self.len], self.queue[1 .. self.len + 1]);
        if (self.canceled) {
            self.canceled = false;
            self.closeChannels();
            task.destroy(self.a);
            return null;
        }
        if (self.timed_out) {
            self.timed_out = false;
            if (task.request == .semantic) {
                if (self.language) |item| item.destroy();
                self.language = null;
                task.result = .{ .semantic = null };
            } else task.result = error.RemoteTimeout;
        }
        if (self.language == null) self.highlight = null;
        if (task.result) |value| {
            if (value == .language) {
                const q = task.request.language;
                if (self.highlight == null or self.highlight.?.uid != q.uid or self.highlight.?.revision != q.doc.revision)
                    self.highlight = .{ .uid = q.uid, .revision = q.doc.revision, .modes = self.language.?.legend.modes };
            }
            if (value == .tree or value == .unchanged) {
                self.state = .online;
                self.failure = null;
                self.retries = 0;
                self.next_scan = now + 10000;
            }
            if (task.stats) |s| self.updateStats(s);
            if (value == .stats) self.updateStats(value.stats);
            if (task.stats != null or value == .stats) self.next_sample = now + 2000;
            if (value == .stats or task.request == .index) self.latency_ms = task.elapsed;
        } else |err| {
            if (err == error.RemoteTimeout or (task.request != .language and (self.state == .connecting or self.backend == null or err == error.RemoteDisconnected or
                err == error.InvalidSftpPacket or err == error.InvalidAgentResponse or err == error.FrameTooLarge))) self.failed(err, now);
        }
        return task;
    }
    if (self.len != 0) {
        self.launch() catch |err| {
            self.failed(err, now);
            return err;
        };
    } else if (self.state == .retrying and now >= self.retry_after) {
        self.state = .connecting;
        self.discarded_write = false;
        try self.submit(.{ .index = .connect });
    } else if (self.state == .online) {
        if (self.backend) |backend| switch (backend) {
            inline else => |client| if (!client.channel.alive()) {
                self.failed(error.RemoteDisconnected, now);
                return error.RemoteDisconnected;
            },
        };
        if (self.connection.profile.mode == .agent) {
            if (now >= self.next_scan) try self.submit(.{ .index = .watch }) else if (now >= self.next_sample) try self.submit(.stats);
        }
    }
    return null;
}

test "idle remote sampling and unchanged scans recycle one bounded task" {
    const t = std.testing;
    const proto = @import("../agent/protocol.zig");
    var meter = t.FailingAllocator.init(t.allocator, .{});
    const a = meter.allocator();
    var storage: PollStorage = .{};
    defer storage.deinit(a);
    var warm: usize = 0;
    for (0..110) |i| {
        const scan = i % 5 == 0;
        const task = try storage.take(a, if (scan) .{ .index = .watch } else .stats);
        defer storage.put(a, task);
        try t.expect(!task.done.load(.acquire) and task.stats == null);
        const scratch = task.arena.allocator();
        const stats: Stats = .{ .total_ticks = i };
        const response = proto.Response{
            .index = if (scan) .{ .first = 1, .removed = 0, .insert = &.{}, .truncated = false } else null,
            .stats = stats,
        };
        const bytes = try proto.encode(scratch, response);
        task.stats = (try proto.decode(proto.Response, scratch, bytes)).stats;
        try t.expectEqual(stats, task.stats.?);
        task.done.store(true, .release);
        if (i == 9) warm = meter.allocated_bytes;
    }
    try t.expectEqual(warm, meter.allocated_bytes);
    const busy = try storage.take(a, .{ .search = "example" });
    storage.put(a, busy);
    try t.expect(storage.spare != null);
    const large = try storage.take(a, .{ .index = .watch });
    _ = try large.arena.allocator().alloc(u8, 96 * 1024);
    storage.put(a, large);
    try t.expect(storage.spare == null);
    try t.expectEqual(meter.allocated_bytes, meter.freed_bytes);
}
