//! OpenSSH ProxyCommand helper. stdout is exclusively the SSH byte stream.
const std = @import("std");
const win = @import("net_win");
const Socket = @import("net/socket.zig");
const proxy = @import("net/proxy.zig");
const system = @import("net/system.zig");

pub fn main(init: std.process.Init) u8 {
    run(init) catch |err| {
        std.debug.print("Zide proxy: {s}\n", .{@errorName(err)});
        return 1;
    };
    return 0;
}

fn run(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 7) return error.InvalidArguments;
    const kind = std.meta.stringToEnum(proxy.Kind, args[1]) orelse return error.InvalidProxy;
    const target = proxy.Endpoint{ .host = args[5], .port = try std.fmt.parseInt(u16, args[6], 10) };
    try target.validate();
    const auth = std.mem.eql(u8, args[4], "credential");
    if (auth and kind != .http and kind != .socks5) return error.InvalidProxy;
    const route: system.Route = switch (kind) {
        .direct => .{ .kind = .direct, .endpoint = target },
        .system => try system.resolve(a, target),
        .socks5, .http => .{ .kind = kind, .endpoint = .{ .host = args[2], .port = try std.fmt.parseInt(u16, args[3], 10) } },
    };
    try Socket.init();
    defer Socket.deinit();
    const socket = try Socket.connect(route.endpoint);
    defer socket.close();
    {
        try socket.timeout(12000);
        const secret = if (auth) try system.credentials(a, route) else null;
        defer if (secret) |s| std.crypto.secureZero(u8, @constCast(s.password));
        switch (route.kind) {
            .http => try @import("net/http_connect.zig").connect(socket, target, secret),
            .socks5 => try @import("net/socks5.zig").connect(socket, target, secret),
            .direct => {},
            .system => unreachable,
        }
        try socket.timeout(0);
    }
    const worker = try std.Thread.spawn(.{}, sendLoop, .{socket});
    defer {
        _ = win.shutdown(socket.handle, win.SD_BOTH);
        while (win.WaitForSingleObject(worker.getHandle(), 20) == win.WAIT_TIMEOUT) _ = win.CancelSynchronousIo(worker.getHandle());
        worker.join();
    }
    var buffer: [32768]u8 = undefined;
    while (socket.read(&buffer)) |count| {
        try std.Io.File.stdout().writeStreamingAll(init.io, buffer[0..count]);
    } else |_| {}
}

fn sendLoop(socket: Socket) void {
    defer _ = win.shutdown(socket.handle, win.SD_BOTH);
    const input = win.GetStdHandle(win.STD_INPUT_HANDLE);
    var data: [32768]u8 = undefined;
    var count: u32 = 0;
    while (win.ReadFile(input, &data, data.len, &count, null) != 0 and count > 0) {
        socket.write(data[0..count]) catch return;
    }
}
