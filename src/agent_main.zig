//! Zide's optional SSH stdio agent. No listener, daemon, installer or shell.
const std = @import("std");
const storage = @import("agent/storage.zig");
const protocol = @import("agent/protocol.zig");
const files = @import("remote/files.zig");
const metrics = @import("agent/metrics.zig");
const Allocator = std.mem.Allocator;

const Stdio = struct {
    io: std.Io,
    pub fn exact(self: Stdio, buf: []u8) !void {
        var offset: usize = 0;
        while (offset < buf.len) {
            const n = try std.Io.File.stdin().readStreaming(self.io, &.{buf[offset..]});
            if (n == 0) return error.EndOfStream;
            offset += n;
        }
    }
    pub fn write(self: Stdio, data: []const u8) !void {
        try std.Io.File.stdout().writeStreamingAll(self.io, data);
    }
};

const Service = struct {
    a: Allocator,
    io: std.Io,
    fs: ?storage = null,
    baseline: []const files.Entry = &.{},
    snapshot: std.heap.ArenaAllocator.State = .{},

    fn deinit(self: *Service) void {
        if (self.fs) |*fs| fs.close();
        self.snapshot.promote(self.a).deinit();
    }
    fn handle(self: *Service, a: Allocator, req: protocol.Request) !protocol.Response {
        if (req.version != protocol.version) return error.AgentVersionMismatch;
        if (req.op == .hello and self.fs == null) {
            self.fs = try storage.open(self.io, req.path);
            return .{ .data = "zide-agent" };
        }
        const fs = if (self.fs) |*value| value else return error.MissingHandshake;
        switch (req.op) {
            .hello => return error.AlreadyInitialized,
            .browse => {
                const list = try fs.list(a, req.path, true);
                return .{ .index = protocol.Delta.between(&.{}, .{ .items = list.items, .truncated = list.truncated }) };
            },
            .index => {
                var next = std.heap.ArenaAllocator.init(self.a);
                errdefer next.deinit();
                const tree = try files.Walker.scan(next.allocator(), fs);
                const delta = protocol.Delta.between(self.baseline, tree);
                self.snapshot.promote(self.a).deinit();
                self.snapshot = next.state;
                self.baseline = tree.items;
                return .{ .index = delta, .stats = metrics.sample(self.io) catch null };
            },
            .stats => return .{ .stats = try metrics.sample(self.io) },
            .read => return .{ .data = try fs.read(a, req.path) },
            .save => try fs.save(a, req),
            .rename => try fs.rename(req.path, req.value),
            .delete => try fs.delete(req.path),
            .mkdir => try fs.mkdir(req.path),
            .search => {
                const tree = try files.Walker.scan(a, fs);
                var results = try files.search(a, self.a, fs, tree.items, req.value);
                results.truncated = results.truncated or tree.truncated;
                return .{ .results = results };
            },
        }
        return .{};
    }
};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2 or !std.mem.eql(u8, args[1], "--stdio")) {
        std.debug.print("zide-agent protocol {d} | use --stdio over SSH\n", .{protocol.version});
        return;
    }
    const stream = Stdio{ .io = init.io };
    var service = Service{ .a = init.gpa, .io = init.io };
    defer service.deinit();
    while (true) {
        var arena = std.heap.ArenaAllocator.init(init.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const req = protocol.receive(protocol.Request, stream, a) catch |err| if (err == error.EndOfStream) return else return err;
        const response = service.handle(a, req) catch |err| protocol.Response{ .failure = @errorName(err) };
        try protocol.send(stream, a, response);
    }
}
