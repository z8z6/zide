//! A private stdio RPC channel. Index baselines belong to the connection;
//! reconnecting always starts with a full snapshot.
const std = @import("std");
const ssh = @import("ssh.zig");
const Channel = @import("channel.zig");
const files = @import("files.zig");
const paths = @import("path.zig");
const proto = @import("../agent/protocol.zig");
const Allocator = std.mem.Allocator;
const Agent = @This();

a: Allocator,
channel: Channel,
snapshot: std.heap.ArenaAllocator.State = .{},
baseline: []const files.Entry = &.{},
last_delta: usize = 0,
stats: ?proto.Stats = null,
windows: bool,

pub fn create(a: Allocator, io: std.Io, controller: *Channel.Controller, c: ssh.Connection) !*Agent {
    const root = c.profile.workspace orelse return error.MissingRemoteRoot;
    const self = try a.create(Agent);
    errdefer a.destroy(self);
    self.* = .{ .a = a, .channel = try Channel.start(a, io, controller, .agent, c, .agent), .windows = c.profile.platform == .windows };
    errdefer self.channel.close();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const reply = try self.call(arena.allocator(), .{ .op = .hello, .path = root });
    if (!std.mem.eql(u8, reply.data orelse "", "zide-agent")) return error.InvalidAgentResponse;
    return self;
}

pub fn destroy(self: *Agent) void {
    self.channel.close();
    self.snapshot.promote(self.a).deinit();
    self.a.destroy(self);
}

fn call(self: *Agent, a: Allocator, req: proto.Request) !proto.Response {
    try proto.send(&self.channel, a, req);
    const reply = try proto.receive(proto.Response, &self.channel, a);
    try reply.check();
    return reply;
}

/// List one directory without changing the project index or walking subtrees.
pub fn browse(self: *Agent, a: Allocator, rel: []const u8) !files.Tree {
    if (rel.len != 0) try paths.validateRelative(rel, self.windows);
    const reply = try self.call(a, .{ .op = .browse, .path = rel });
    const delta = reply.index orelse return error.InvalidAgentResponse;
    if (delta.first != 0 or delta.removed != 0 or delta.insert.len > files.max_nodes) return error.InvalidAgentResponse;
    for (delta.insert) |entry| if (!paths.component(entry.path, self.windows)) return error.InvalidAgentResponse;
    return .{ .items = delta.insert, .truncated = delta.truncated };
}

/// The returned paths live until the next index operation.
pub fn scan(self: *Agent, a: Allocator) !files.Tree {
    const reply = try self.call(a, .{ .op = .index });
    const delta = reply.index orelse return error.InvalidAgentResponse;
    if (delta.first > self.baseline.len or delta.removed > self.baseline.len - delta.first) return error.InvalidAgentResponse;
    self.last_delta = delta.insert.len + delta.removed;
    self.stats = reply.stats;
    if (self.last_delta == 0) return .{ .items = self.baseline, .truncated = delta.truncated };
    var next = std.heap.ArenaAllocator.init(self.a);
    errdefer next.deinit();
    const tree = try delta.apply(next.allocator(), self.baseline);
    for (tree.items) |entry| try paths.validateRelative(entry.path, self.windows);
    self.snapshot.promote(self.a).deinit();
    self.snapshot = next.state;
    self.baseline = tree.items;
    return tree;
}

pub fn sample(self: *Agent, a: Allocator) !proto.Stats {
    const reply = try self.call(a, .{ .op = .stats });
    self.stats = reply.stats orelse return error.InvalidAgentResponse;
    return self.stats.?;
}
pub fn read(self: *Agent, a: Allocator, rel: []const u8) ![]const u8 {
    try paths.validateRelative(rel, self.windows);
    const reply = try self.call(a, .{ .op = .read, .path = rel });
    const data = reply.data orelse return error.InvalidAgentResponse;
    if (data.len > files.max_bytes) return error.FileTooLarge;
    return data;
}
pub fn save(self: *Agent, a: Allocator, rel: []const u8, original: ?[]const u8, data: []const u8) !void {
    try paths.validateRelative(rel, self.windows);
    if (data.len > files.max_bytes) return error.FileTooLarge;
    const req = if (original) |before| proto.Request{ .op = .save, .path = rel, .patch = proto.Patch.between(before, data) } else proto.Request{ .op = .save, .path = rel, .value = data };
    _ = try self.call(a, req);
}
pub fn search(self: *Agent, a: Allocator, query: []const u8) !files.Results {
    const reply = try self.call(a, .{ .op = .search, .value = query });
    const results = reply.results orelse return error.InvalidAgentResponse;
    if (results.items.len > 128) return error.InvalidAgentResponse;
    for (results.items) |item| try paths.validateRelative(item.path, self.windows);
    return results;
}
pub fn rename(self: *Agent, a: Allocator, from: []const u8, to: []const u8) !void {
    try paths.validateRelative(from, self.windows);
    try paths.validateRelative(to, self.windows);
    _ = try self.call(a, .{ .op = .rename, .path = from, .value = to });
}
pub fn delete(self: *Agent, a: Allocator, rel: []const u8) !void {
    try paths.validateRelative(rel, self.windows);
    _ = try self.call(a, .{ .op = .delete, .path = rel });
}
pub fn mkdir(self: *Agent, a: Allocator, rel: []const u8) !void {
    try paths.validateRelative(rel, self.windows);
    _ = try self.call(a, .{ .op = .mkdir, .path = rel });
}
