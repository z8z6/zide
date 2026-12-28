//! Opt-in integration test. Requires a dedicated SSH test profile and a
//! disposable project. No personal connection is chosen implicitly.
const std = @import("std");
const ssh = @import("remote/ssh.zig");
const Channel = @import("remote/channel.zig");
const Sftp = @import("remote/sftp.zig");
const files = @import("remote/files.zig");
const Registry = @import("remote/registry.zig");

pub fn main(proc: std.process.Init) !void {
    const arena = proc.arena.allocator();
    const env = proc.environ_map;
    const root = try @import("testing/ssh_fixture.zig").rootPath(proc);
    var registry = Registry{};
    defer registry.deinit(proc.gpa);
    const data = env.get("ZIDE_STATE") orelse return error.TestStateRequired;
    try registry.reload(proc, try std.fs.path.join(arena, &.{ data, "config" }), null);
    const c = try (try registry.resolve(.{ .name = "probe", .host = "probe", .workspace = root })).copy(arena);
    var control = Channel.Controller{};
    const client = try Sftp.create(proc.gpa, proc.io, &control, c);
    defer client.destroy();
    const tree = try files.Walker.scan(arena, client);
    std.debug.print("SFTP scan: {d} entries\n", .{tree.items.len});
    const src = try client.read(arena, "src/main.zig");
    const upper = try client.read(arena, "src/Main.zig");
    if (std.mem.eql(u8, src, upper)) return error.CaseCollapsed;
    const results = try files.search(arena, proc.gpa, client, tree.items, "pub fn main");
    if (results.items.len == 0) return error.MissingSearchResult;
    try std.testing.expectError(error.InvalidRemotePath, client.read(arena, "../secret"));
    var random: [8]u8 = undefined;
    proc.io.random(&random);
    const name = try std.fmt.allocPrint(arena, "src/测试 file-{x}.zig", .{&random});
    const moved = try std.fmt.allocPrint(arena, "src/移 动-{x}.zig", .{&random});
    const data = try arena.alloc(u8, 100000);
    @memset(data, 'x');
    try client.save(arena, name, null, data);
    try std.testing.expectError(error.PathAlreadyExists, client.save(arena, name, null, "other"));
    try std.testing.expectEqualSlices(u8, data, try client.read(arena, name));
    try client.save(arena, name, data, "// 你好\r\n");
    try std.testing.expectError(error.FileChanged, client.save(arena, name, data, "mismatch"));
    try client.rename(arena, name, moved);
    try std.testing.expectEqualStrings("// 你好\r\n", try client.read(arena, moved));
    try client.delete(arena, moved);
    try std.testing.expectError(error.FileNotFound, client.read(arena, moved));
    std.debug.print("SFTP read, create, conflict, atomic replace, rename, delete and search OK\n", .{});
    var task = try Channel.start(proc.gpa, proc.io, &control, .task, c, .{ .check = "src/main.zig" });
    defer task.close();
    const checked = try task.runTask(arena);
    if (!checked.term.success()) {
        std.debug.print("{s}\n", .{checked.stderr});
        return error.RemoteCheckFailed;
    }
    std.debug.print("SSH exec: zig ast-check OK\n", .{});

    const agent = try @import("remote/agent.zig").create(proc.gpa, proc.io, &control, c);
    defer agent.destroy();
    const initial = try agent.scan(arena);
    if (initial.items.len == 0 or agent.stats == null or agent.stats.?.total_memory == 0) return error.BadMetrics;
    _ = try agent.scan(arena);
    if (agent.last_delta != 0) return error.RedundantScan;
    try agent.save(arena, name, null, "// 中文草稿\n");
    _ = try agent.scan(arena);
    if (agent.last_delta == 0) return error.MissingIncrement;
    try agent.save(arena, name, "// 中文草稿\n", "// 中文草稿 2\n");
    try std.testing.expectError(error.FileChanged, agent.save(arena, name, "// 中文草稿\n", "not saved"));
    try std.testing.expectEqualStrings("// 中文草稿 2\n", try agent.read(arena, name));
    try agent.rename(arena, name, moved);
    const hits = try agent.search(arena, "中文草稿");
    try std.testing.expectEqual(1, hits.items.len);
    try std.testing.expectEqualStrings(moved, hits.items[0].path);
    try agent.delete(arena, moved);
    const stats = try agent.sample(arena);
    std.debug.print("Agent scan, incremental index, edits, conflict, search, rename, delete and metrics OK ({d} MiB RAM)\n", .{stats.total_memory / 1024 / 1024});
    task.close();
    task = try Channel.start(proc.gpa, proc.io, &control, .task, c, .build);
    const result = try task.runTask(arena);
    if (!result.term.success()) {
        std.debug.print("{s}\n", .{result.stderr});
        return error.RemoteBuildFailed;
    }
    std.debug.print("SSH exec: zig build OK\n", .{});

    const lsp = try @import("remote/lsp.zig").create(proc.gpa, proc.io, &control, c);
    defer lsp.destroy();
    const text = "const Fruit = struct { apples: u32, bananas: u32 };\nfn demo(f: Fruit) void { _ = f.ap; }\n";
    const offset = std.mem.find(u8, text, "f.ap").? + 4;
    const answer = try lsp.query(arena, .{ .path = "src/main.zig", .text = text, .offset = offset, .revision = 7 }, false);
    if (answer.completion.len == 0 or !std.mem.eql(u8, answer.completion[0].label, "apples")) return error.MissingRemoteCompletion;
    const updated = "const Value = u32;\npub fn demo(f: Value) Value { return f; }\n";
    const target = try lsp.query(arena, .{ .path = "src/main.zig", .text = updated, .offset = std.mem.findLast(u8, updated, "Value").? + 1, .revision = 8 }, true);
    try std.testing.expectEqualStrings("src/main.zig", target.definition.relative);
    try std.testing.expectEqual(0, target.definition.position.line);
    std.debug.print("ZLS completion and definition on two unsaved versions OK\n", .{});

    try exerciseQueue(proc, c);
    try exerciseForwards(proc, c);
}

fn exerciseForwards(proc: std.process.Init, connection: ssh.Connection) !void {
    const Socket = @import("net/socket.zig");
    const Tunnel = @import("remote/tunnel.zig");
    const Forward = @import("remote/profile.zig").Forward;
    try Socket.init();
    defer Socket.deinit();
    const rules = [_]Forward{
        .{ .type = .local, .port = 28323, .target = 48222 },
        .{ .type = .dynamic, .port = 28324 },
        .{ .type = .remote, .port = 28325, .target = 48222 },
    };
    var tunnels: [rules.len]Tunnel = @splat(.{});
    defer for (&tunnels) |*t| t.stop(proc.io);
    for (rules, &tunnels) |rule, *t| try t.start(proc.gpa, proc.io, connection, rule);
    win.Sleep(1500);
    for (rules, &tunnels) |rule, *t| {
        _ = t.poll(proc.io);
        try std.testing.expectEqual(Tunnel.State.running, t.state);
        const socket = try Socket.connect(.{ .host = "127.0.0.1", .port = rule.port });
        defer socket.close();
        try socket.timeout(5000);
        if (rule.type == .dynamic)
            try @import("net/socks5.zig").connect(socket, .{ .host = "127.0.0.1", .port = 48222 }, null);
        var banner: [4]u8 = undefined;
        try socket.exact(&banner);
        try std.testing.expectEqualStrings("SSH-", &banner);
        if (rule.type == .dynamic) {
            // Exercise the actual proxy binary and OpenSSH command built
            // for a profile, in addition to the raw SOCKS handshake.
            var proxied = connection;
            proxied.proxy = .{ .id = "test", .type = .socks5, .host = "127.0.0.1", .port = rule.port };
            var via_socks = Channel.Controller{};
            const files_through_proxy = try Sftp.create(proc.gpa, proc.io, &via_socks, proxied);
            defer files_through_proxy.destroy();
            const file = try files_through_proxy.read(proc.arena.allocator(), "src/main.zig");
            if (!std.mem.startsWith(u8, file, "const")) return error.ProxyReadFailed;
            std.debug.print("OpenSSH SFTP through zide-proxy and dynamic SOCKS5 OK\n", .{});
        }
        t.stop(proc.io);
        try std.testing.expectEqual(Tunnel.State.off, t.state);
        std.debug.print("{t} tunnel carried the test server banner and stopped OK\n", .{rule.type});
    }
    var via = connection;
    via.profile.jump = "jump";
    var control = Channel.Controller{};
    const jumped = try Sftp.create(proc.gpa, proc.io, &control, via);
    defer jumped.destroy();
    const bytes = try jumped.read(proc.arena.allocator(), "src/main.zig");
    if (!std.mem.startsWith(u8, bytes, "const")) return error.JumpReadFailed;
    std.debug.print("ProxyJump to the isolated SFTP server OK\n", .{});
}

const Remote = @import("workspace/remote.zig");
const win = @import("win").api;
fn next(remote: *Remote) !*Remote.Task {
    const start = win.GetTickCount64();
    while (win.GetTickCount64() - start < 20000) {
        if (try remote.poll(win.GetTickCount64())) |task| return task;
        win.Sleep(10);
    }
    return error.RemoteTestTimeout;
}
fn exerciseQueue(proc: std.process.Init, connection: ssh.Connection) !void {
    const Workspace = @import("editor/workspace.zig");
    var ws = try Workspace.connect(proc.gpa, proc.io, connection);
    defer ws.deinit();
    const remote = ws.remote().?;
    try std.testing.expectError(error.RemoteBusy, remote.submit(.{ .mkdir = "never_sent" }));
    try remote.submit(.{ .open = .{ .path = "src/main.zig" } });
    const scanned = try next(remote);
    defer scanned.destroy(proc.gpa);
    try ws.files.mount(proc.gpa, connection.profile.workspace.?, true, (try scanned.result).tree);
    const loaded = try next(remote);
    defer loaded.destroy(proc.gpa);
    if (!std.mem.startsWith(u8, (try loaded.result).text, "const")) return error.ReadFailed;
    try remote.disconnect();
    try std.testing.expectError(error.RemoteOffline, remote.submit(.{ .index = .refresh }));
    try remote.reconnect();
    const refreshed = try next(remote);
    defer refreshed.destroy(proc.gpa);
    _ = try refreshed.result;
    // Simulate dropping the transported connection, without touching
    // sshd or any unrelated session. The queued write must not replay.
    remote.controller.stop(proc.io);
    try remote.submit(.{ .open = .{ .path = "src/main.zig" } });
    try remote.submit(.{ .mkdir = "never_sent" });
    const failed = try next(remote);
    defer failed.destroy(proc.gpa);
    try std.testing.expectError(error.RemoteDisconnected, failed.result);
    try std.testing.expect(remote.discarded_write and remote.len == 0 and remote.state == .retrying);
    const recovered = try next(remote);
    defer recovered.destroy(proc.gpa);
    const recovered_tree = (try recovered.result).tree;
    for (recovered_tree.items) |entry| if (std.mem.eql(u8, entry.path, "never_sent")) return error.ReplayedWrite;
    try std.testing.expect(remote.state == .online and remote.retries == 0);
    std.debug.print("Ordered work, manual reconnect, unexpected disconnect, automatic retry without write replay OK\n", .{});
}
