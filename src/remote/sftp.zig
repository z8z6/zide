//! One persistent, ordered SFTP v3 stream per remote layer. No shell
//! parsing or temporary local copies. All calls execute on the I/O worker.
const std = @import("std");
const ssh = @import("ssh.zig");
const Channel = @import("channel.zig");
const packet = @import("sftp_packet.zig");
const files = @import("files.zig");
const paths = @import("path.zig");
const Client = @This();
const Allocator = std.mem.Allocator;
const chunk = 32768;
const rename_ext = "posix-rename@openssh.com";
const sync_ext = "fsync@openssh.com";

a: Allocator,
channel: Channel,
root: []const u8,
windows: bool,
id: u32 = 0,
atomic_replace: bool = false,
sync: bool = false,
buffer: [256 * 1024]u8 = undefined,

pub fn create(a: Allocator, io: std.Io, controller: *Channel.Controller, c: ssh.Connection) !*Client {
    const root = c.profile.workspace orelse return error.MissingRemoteRoot;
    const self = try a.create(Client);
    errdefer a.destroy(self);
    self.* = .{ .a = a, .channel = try Channel.start(a, io, controller, .files, c, .sftp), .root = "", .windows = c.profile.platform == .windows };
    errdefer self.channel.close();
    const hello = packet.Writer.start(&self.buffer, .init, 3);
    var version = try self.exchange(hello, .version, 3);
    while (version.rest.len > 0) {
        const ext = try version.string();
        const value = try version.string();
        if (!std.mem.eql(u8, value, "1")) continue;
        if (std.mem.eql(u8, ext, rename_ext)) self.atomic_replace = true;
        if (std.mem.eql(u8, ext, sync_ext)) self.sync = true;
    }
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const tmp = arena.allocator();
    const wire = if (self.windows) try std.mem.concat(tmp, u8, &.{ "/", root }) else root;
    const resolved = try self.canonical(wire);
    if (!std.mem.startsWith(u8, resolved, "/") or !paths.printable(resolved)) return error.InvalidRemotePath;
    self.root = try a.dupe(u8, resolved);
    errdefer a.free(self.root);
    if (!(try self.stat(self.root)).directory()) return error.NotDir;
    return self;
}

pub fn destroy(self: *Client) void {
    self.channel.close();
    self.a.free(self.root);
    self.a.destroy(self);
}

fn begin(self: *Client, tag: packet.Type) packet.Writer {
    self.id +%= 1;
    return packet.Writer.start(&self.buffer, tag, self.id);
}

fn exchange(self: *Client, w: packet.Writer, kind: packet.Type, id: u32) !packet.Reader {
    try self.channel.write(w.finish());
    try self.channel.exact(self.buffer[0..4]);
    const len = std.mem.readInt(u32, self.buffer[0..4], .big);
    if (len > self.buffer.len or len < 5) return error.InvalidSftpPacket;
    try self.channel.exact(self.buffer[0..len]);
    var reply = packet.Reader{ .rest = self.buffer[0..len] };
    try reply.expect(kind, id);
    return reply;
}

fn request(self: *Client, w: packet.Writer, kind: packet.Type) !packet.Reader {
    return self.exchange(w, kind, self.id);
}
fn single(self: *Client, tag: packet.Type, value: []const u8, kind: packet.Type) !packet.Reader {
    var w = self.begin(tag);
    try w.string(value);
    return self.request(w, kind);
}
fn stat(self: *Client, path: []const u8) !packet.Attributes {
    var r = try self.single(.lstat, path, .attrs);
    return r.attributes();
}

fn canonical(self: *Client, path: []const u8) ![]const u8 {
    var r = try self.single(.realpath, path, .name);
    if (try r.int(u32) != 1) return error.InvalidSftpPacket;
    return r.string();
}

fn resolve(self: *Client, a: Allocator, rel: []const u8) ![]const u8 {
    if (rel.len == 0) return error.InvalidRemotePath;
    try paths.validateRelative(rel, self.windows);
    const full = try paths.join(a, self.root, rel);
    // Do not traverse a parent symlink introduced since the tree was listed.
    if (std.mem.findScalarLast(u8, rel, '/')) |last| {
        const parent = try paths.join(a, self.root, rel[0..last]);
        if (!std.mem.eql(u8, parent, try self.canonical(parent))) return error.OutsideRemoteRoot;
    }
    return full;
}

const Handle = struct {
    data: [256]u8 = undefined,
    len: usize = 0,
    fn take(r: *packet.Reader) !Handle {
        var handle = Handle{};
        const raw = try r.string();
        if (raw.len > handle.data.len) return error.InvalidSftpPacket;
        @memcpy(handle.data[0..raw.len], raw);
        handle.len = raw.len;
        return handle;
    }
    fn bytes(self: *const Handle) []const u8 {
        return self.data[0..self.len];
    }
};

fn open(self: *Client, path: []const u8, mode: ?u32) !Handle {
    var w = self.begin(.open);
    try w.string(path);
    // SSH_FXF_WRITE | CREAT | EXCL for private, unique staging files.
    try w.int(u32, if (mode != null) 0x2a else 1);
    try w.int(u32, if (mode != null) 4 else 0);
    if (mode) |bits| try w.int(u32, bits);
    var reply = try self.request(w, .handle);
    return Handle.take(&reply);
}
fn close(self: *Client, h: *const Handle) !void {
    _ = try self.single(.close, h.bytes(), .status);
}

pub fn children(self: *Client, a: Allocator, rel: []const u8) !files.Children {
    return self.list(a, rel, true);
}

/// A user browsing one directory can choose dotfiles and files the project
/// index does not recognize. Keep the same component and symlink checks.
pub fn browse(self: *Client, a: Allocator, rel: []const u8) !files.Children {
    return self.list(a, rel, false);
}

fn list(self: *Client, a: Allocator, rel: []const u8, indexing: bool) !files.Children {
    const dir = if (rel.len == 0) self.root else try self.resolve(a, rel);
    if (rel.len != 0 and !(try self.stat(dir)).directory()) return error.AccessDenied;
    var response = try self.single(.opendir, dir, .handle);
    const h = try Handle.take(&response);
    defer self.close(&h) catch {};
    var out: std.ArrayList(files.Entry) = .empty;
    var listed: usize = 0;
    while (true) {
        var r = self.single(.readdir, h.bytes(), .name) catch |err| if (err == error.SftpEnd) break else return err;
        const count = try r.int(u32);
        if (count == 0) break;
        for (0..count) |_| {
            listed += 1;
            if (listed > 65536 or out.items.len >= files.max_nodes) return .{ .items = out.items, .truncated = true };
            const name = try r.string();
            _ = try r.string();
            const attr = try r.attributes();
            if (!attr.regular() and !attr.directory()) continue;
            if (indexing) {
                if (!files.Children.allowed(name, attr.directory(), self.windows)) continue;
            } else if (!paths.component(name, self.windows)) continue;
            const path = if (rel.len == 0) try a.dupe(u8, name) else try paths.join(a, rel, name);
            try out.append(a, .{ .path = path, .folder = attr.directory(), .size = attr.size, .modified = attr.mtime });
        }
    }
    return .{ .items = out.items };
}

pub fn read(self: *Client, a: Allocator, rel: []const u8) ![]const u8 {
    const full = try self.resolve(a, rel);
    const attrs = try self.stat(full);
    if (!attrs.regular()) return error.AccessDenied;
    if (attrs.size > files.max_bytes) return error.FileTooLarge;
    const h = try self.open(full, null);
    defer self.close(&h) catch {};
    var bytes: std.ArrayList(u8) = .empty;
    try bytes.ensureTotalCapacity(a, @intCast(attrs.size));
    while (true) {
        var w = self.begin(.read);
        try w.string(h.bytes());
        try w.int(u64, bytes.items.len);
        try w.int(u32, chunk);
        var r = self.request(w, .data) catch |err| if (err == error.SftpEnd) break else return err;
        const part = try r.string();
        if (part.len == 0 or part.len > chunk) return error.InvalidSftpPacket;
        if (bytes.items.len + part.len > files.max_bytes) return error.FileTooLarge;
        try bytes.appendSlice(a, part);
    }
    if (bytes.items.len != attrs.size) return error.FileChanged;
    return bytes.items;
}

fn upload(self: *Client, tmp: []const u8, data: []const u8, mode: u32) !void {
    const h = try self.open(tmp, 0o600);
    errdefer _ = self.single(.remove, tmp, .status) catch {};
    var closed = false;
    errdefer if (!closed) self.close(&h) catch {};
    var offset: usize = 0;
    while (offset < data.len) {
        const n = @min(data.len - offset, chunk);
        var w = self.begin(.write);
        try w.string(h.bytes());
        try w.int(u64, offset);
        try w.string(data[offset..][0..n]);
        _ = try self.request(w, .status);
        offset += n;
    }
    if (self.sync) {
        var w = self.begin(.extended);
        try w.string(sync_ext);
        try w.string(h.bytes());
        _ = try self.request(w, .status);
    }
    try self.close(&h);
    closed = true;
    if (!self.windows and mode != 0o600) {
        var w = self.begin(.setstat);
        try w.string(tmp);
        try w.int(u32, 4);
        try w.int(u32, mode);
        _ = try self.request(w, .status);
    }
}

fn move(self: *Client, from: []const u8, to: []const u8, replace: bool) !void {
    var w = self.begin(if (replace) .extended else .rename);
    if (replace) try w.string(rename_ext);
    try w.string(from);
    try w.string(to);
    _ = try self.request(w, .status);
}

fn missing(self: *Client, full: []const u8) !void {
    _ = self.stat(full) catch |err| if (err == error.FileNotFound) return else return err;
    return error.PathAlreadyExists;
}

/// Stage first, compare the original immediately before rename, and fail
/// closed when the server cannot replace an existing file atomically.
pub fn save(self: *Client, a: Allocator, rel: []const u8, original: ?[]const u8, data: []const u8) !void {
    if (data.len > files.max_bytes) return error.FileTooLarge;
    const full = try self.resolve(a, rel);
    var mode: u32 = 0o600;
    if (original != null) {
        if (!self.atomic_replace) return error.AtomicReplaceUnavailable;
        const attr = self.stat(full) catch |err| if (err == error.FileNotFound) return error.FileChanged else return err;
        if (!attr.regular()) return error.AccessDenied;
        mode = attr.mode & 0o777;
    } else try self.missing(full);
    var random: [16]u8 = undefined;
    self.channel.io.random(&random);
    const parent = full[0 .. std.mem.findScalarLast(u8, full, '/').? + 1];
    const tmp = try std.fmt.allocPrint(a, "{s}.zide-{x}.tmp", .{ parent, &random });
    try self.upload(tmp, data, mode);
    errdefer _ = self.single(.remove, tmp, .status) catch {};
    if (original) |expected| {
        const disk = self.read(a, rel) catch |err| if (err == error.FileNotFound or err == error.FileTooLarge) return error.FileChanged else return err;
        if (!std.mem.eql(u8, expected, disk)) return error.FileChanged;
    }
    try self.move(tmp, full, original != null);
}

pub fn rename(self: *Client, a: Allocator, from: []const u8, to: []const u8) !void {
    const src = try self.resolve(a, from);
    const dst = try self.resolve(a, to);
    if (!(try self.stat(src)).regular()) return error.AccessDenied;
    try self.missing(dst);
    try self.move(src, dst, false);
}

pub fn delete(self: *Client, a: Allocator, rel: []const u8) !void {
    const full = try self.resolve(a, rel);
    if (!(try self.stat(full)).regular()) return error.AccessDenied;
    _ = try self.single(.remove, full, .status);
}

pub fn mkdir(self: *Client, a: Allocator, rel: []const u8) !void {
    const full = try self.resolve(a, rel);
    var w = self.begin(.mkdir);
    try w.string(full);
    try w.int(u32, 0);
    _ = try self.request(w, .status);
}
