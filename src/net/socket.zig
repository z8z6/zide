//! Blocking WinSock transport used only inside the ProxyCommand process.
const std = @import("std");
const win = @import("net_win");
const Endpoint = @import("proxy.zig").Endpoint;
const Socket = @This();
handle: win.SOCKET,

pub fn init() !void {
    var data: win.WSADATA = undefined;
    if (win.WSAStartup(0x0202, &data) != 0) return error.NetworkUnavailable;
}
pub fn deinit() void {
    _ = win.WSACleanup();
}

pub fn connect(endpoint: Endpoint) !Socket {
    try endpoint.validate();
    var host_bytes: [256]u8 = undefined;
    const host = try std.fmt.bufPrint(&host_bytes, "{s}\x00", .{endpoint.host});
    var port_bytes: [6]u8 = undefined;
    const port = try std.fmt.bufPrint(&port_bytes, "{d}\x00", .{endpoint.port});
    const hints: win.ADDRINFOA = .{ .ai_family = win.AF_UNSPEC, .ai_socktype = win.SOCK_STREAM, .ai_protocol = win.IPPROTO_TCP };
    var head: [*c]win.ADDRINFOA = null;
    if (win.getaddrinfo(host.ptr, port.ptr, &hints, &head) != 0) return error.HostNotFound;
    defer win.freeaddrinfo(head);
    var it = head;
    while (it != null) : (it = it.*.ai_next) {
        const info = it.*;
        const fd = win.socket(info.ai_family, info.ai_socktype, info.ai_protocol);
        if (fd == win.INVALID_SOCKET) continue;
        if (win.connect(fd, info.ai_addr, @intCast(info.ai_addrlen)) == 0) return .{ .handle = fd };
        _ = win.closesocket(fd);
    }
    return error.ConnectFailed;
}

pub fn timeout(self: Socket, ms: u32) !void {
    for ([_]c_int{ win.SO_RCVTIMEO, win.SO_SNDTIMEO }) |opt| {
        if (win.setsockopt(self.handle, win.SOL_SOCKET, opt, @ptrCast(&ms), @sizeOf(u32)) != 0) return error.SocketTimeout;
    }
}
pub fn close(self: Socket) void {
    _ = win.closesocket(self.handle);
}
pub fn read(self: Socket, buf: []u8) !usize {
    const n = win.recv(self.handle, @ptrCast(buf.ptr), @intCast(buf.len), 0);
    if (n <= 0) return error.EndOfStream;
    return @intCast(n);
}
pub fn exact(self: Socket, buf: []u8) !void {
    var count: usize = 0;
    while (count < buf.len) count += try self.read(buf[count..]);
}
pub fn write(self: Socket, buf: []const u8) !void {
    var sent: usize = 0;
    while (sent < buf.len) {
        const n = win.send(self.handle, @ptrCast(buf[sent..].ptr), @intCast(buf.len - sent), 0);
        if (n <= 0) return error.ConnectionClosed;
        sent += @intCast(n);
    }
}
