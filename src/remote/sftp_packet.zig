//! SFTP v3 packet codec. The caller bounds frames and owns the backing buffer.
const std = @import("std");
pub const Type = enum(u8) {
    init = 1,
    version = 2,
    open = 3,
    close = 4,
    read = 5,
    write = 6,
    lstat = 7,
    setstat = 9,
    opendir = 11,
    readdir = 12,
    remove = 13,
    mkdir = 14,
    rmdir = 15,
    realpath = 16,
    rename = 18,
    status = 101,
    handle = 102,
    data = 103,
    name = 104,
    attrs = 105,
    extended = 200,
    _,
};

pub const Writer = struct {
    buf: []u8,
    pos: usize = 4,
    pub fn start(buf: []u8, tag: Type, id: u32) Writer {
        var self = Writer{ .buf = buf };
        self.buf[4] = @backingInt(tag);
        self.pos = 5;
        self.int(u32, id) catch unreachable;
        return self;
    }
    pub fn int(self: *Writer, comptime T: type, value: T) !void {
        if (self.buf.len - self.pos < @sizeOf(T)) return error.SftpPacketTooLarge;
        std.mem.writeInt(T, self.buf[self.pos..][0..@sizeOf(T)], value, .big);
        self.pos += @sizeOf(T);
    }
    pub fn string(self: *Writer, value: []const u8) !void {
        try self.int(u32, @intCast(value.len));
        if (value.len > self.buf.len - self.pos) return error.SftpPacketTooLarge;
        @memcpy(self.buf[self.pos..][0..value.len], value);
        self.pos += value.len;
    }
    pub fn finish(self: Writer) []const u8 {
        std.mem.writeInt(u32, self.buf[0..4], @intCast(self.pos - 4), .big);
        return self.buf[0..self.pos];
    }
};

pub const Attributes = struct {
    size: u64 = 0,
    mode: u32 = 0,
    mtime: u32 = 0,
    pub fn directory(self: Attributes) bool {
        return self.mode & 0o170000 == 0o040000;
    }
    pub fn regular(self: Attributes) bool {
        return self.mode & 0o170000 == 0o100000;
    }
};

pub const Reader = struct {
    rest: []const u8,
    pub fn int(self: *Reader, comptime T: type) !T {
        if (self.rest.len < @sizeOf(T)) return error.InvalidSftpPacket;
        const value = std.mem.readInt(T, self.rest[0..@sizeOf(T)], .big);
        self.rest = self.rest[@sizeOf(T)..];
        return value;
    }
    pub fn string(self: *Reader) ![]const u8 {
        const n = try self.int(u32);
        if (n > self.rest.len) return error.InvalidSftpPacket;
        const s = self.rest[0..n];
        self.rest = self.rest[n..];
        return s;
    }
    pub fn attributes(self: *Reader) !Attributes {
        var attr = Attributes{};
        const flags = try self.int(u32);
        if (flags & 0x7ffffff0 != 0) return error.InvalidSftpPacket;
        if (flags & 1 != 0) attr.size = try self.int(u64);
        if (flags & 2 != 0) _ = try self.int(u64);
        if (flags & 4 != 0) attr.mode = try self.int(u32);
        if (flags & 8 != 0) {
            _ = try self.int(u32);
            attr.mtime = try self.int(u32);
        }
        if (flags & 0x80000000 != 0) for (0..try self.int(u32)) |_| {
            _ = try self.string();
            _ = try self.string();
        };
        return attr;
    }
    pub fn expect(self: *Reader, kind: Type, id: u32) !void {
        const tag: Type = @fromBackingInt(@intCast(try self.int(u8)));
        if (try self.int(u32) != id) return error.InvalidSftpPacket;
        if (tag == .status) {
            return switch (try self.int(u32)) {
                0 => if (kind != .status) error.InvalidSftpPacket else {},
                1 => error.SftpEnd,
                2 => error.FileNotFound,
                3 => error.AccessDenied,
                8 => error.UnsupportedSftpOperation,
                else => error.SftpFailure,
            };
        }
        if (tag != kind) return error.InvalidSftpPacket;
    }
};

test "SFTP malformed lengths, unsolicited ids and unexpected packet types are rejected" {
    const t = std.testing;
    var r = Reader{ .rest = "\xff\xff\xff\xff0" };
    try t.expectError(error.InvalidSftpPacket, r.string());
    var bytes: [64]u8 = undefined;
    var w = Writer.start(&bytes, .data, 4);
    try w.string("ok");
    r = .{ .rest = w.finish()[4..] };
    try t.expectError(error.InvalidSftpPacket, r.expect(.data, 5));
    r = .{ .rest = w.finish()[4..] };
    try t.expectError(error.InvalidSftpPacket, r.expect(.attrs, 4));
    r = .{ .rest = w.finish()[4..] };
    try r.expect(.data, 4);
    try t.expectEqualStrings("ok", try r.string());
}
