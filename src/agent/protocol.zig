//! Length-prefixed UTF-8 JSON inside an authenticated SSH session. There is
//! no listener and no general command execution operation in this protocol.
const std = @import("std");
const files = @import("../remote/files.zig");
const Allocator = std.mem.Allocator;
pub const version: u16 = 1;
pub const max_frame = 26 * 1024 * 1024;
pub const Request = struct {
    version: u16 = version_number,
    op: enum { hello, index, read, save, rename, delete, mkdir, search, stats, browse },
    path: []const u8 = "",
    value: []const u8 = "",
    patch: ?Patch = null,
};
const version_number = version;
pub const Response = struct {
    version: u16 = version_number,
    failure: ?[]const u8 = null,
    data: ?[]const u8 = null,
    index: ?Delta = null,
    results: ?files.Results = null,
    stats: ?Stats = null,

    pub fn check(self: Response) !void {
        if (self.version != version) return error.AgentVersionMismatch;
        const name = self.failure orelse return;
        inline for (.{ error.FileChanged, error.InvalidRemotePath, error.OutsideRemoteRoot, error.FileNotFound, error.NotDir, error.FileTooLarge, error.NotUtf8Text, error.PathAlreadyExists, error.AccessDenied, error.InvalidQuery, error.AgentVersionMismatch, error.InvalidPatch }) |err| {
            if (std.mem.eql(u8, name, @errorName(err))) return err;
        }
        return error.RemoteOperationFailed;
    }
};

pub const Stats = struct {
    total_ticks: u64 = 0,
    idle_ticks: u64 = 0,
    total_memory: u64 = 0,
    available_memory: u64 = 0,

    pub fn cpu(self: Stats, previous: Stats) ?f32 {
        if (previous.total_ticks == 0 or self.total_ticks <= previous.total_ticks or self.idle_ticks < previous.idle_ticks) return null;
        const total = self.total_ticks - previous.total_ticks;
        const idle = self.idle_ticks - previous.idle_ticks;
        return 100 * @as(f32, @floatFromInt(total -| idle)) / @as(f32, @floatFromInt(total));
    }
};

fn same(a: files.Entry, b: files.Entry) bool {
    return a.folder == b.folder and a.size == b.size and a.modified == b.modified and std.mem.eql(u8, a.path, b.path);
}

/// A contiguous replacement in display order. An unchanged scan is O(1) on
/// the wire, even for a large workspace. The SSH stream orders the baselines.
pub const Delta = struct {
    first: usize,
    removed: usize,
    insert: []const files.Entry,
    truncated: bool,

    pub fn between(old: []const files.Entry, tree: files.Tree) Delta {
        const next = tree.items;
        const n = @min(old.len, next.len);
        var first: usize = 0;
        while (first < n and same(old[first], next[first])) first += 1;
        var suffix: usize = 0;
        while (suffix < n - first and same(old[old.len - suffix - 1], next[next.len - suffix - 1])) suffix += 1;
        return .{ .first = first, .removed = old.len - first - suffix, .insert = next[first .. next.len - suffix], .truncated = tree.truncated };
    }

    pub fn apply(self: Delta, a: Allocator, old: []const files.Entry) !files.Tree {
        if (self.first > old.len or self.removed > old.len - self.first or self.insert.len > files.max_nodes or
            old.len - self.removed + self.insert.len > files.max_nodes) return error.InvalidAgentResponse;
        const result = try a.alloc(files.Entry, old.len - self.removed + self.insert.len);
        var pos: usize = 0;
        for ([_][]const files.Entry{ old[0..self.first], self.insert, old[self.first + self.removed ..] }) |part| {
            for (part) |item| {
                result[pos] = item;
                result[pos].path = try a.dupe(u8, item.path);
                pos += 1;
            }
        }
        return .{ .items = result, .truncated = self.truncated };
    }
};

fn boundary(s: []const u8, i: usize) bool {
    return i == s.len or s[i] & 0xc0 != 0x80;
}
fn digest(bytes: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &out, .{});
    return out;
}

/// The base digest protects against replacing a remote edit. Prefix and
/// suffix lengths are bytes and always end at a UTF-8 boundary.
pub const Patch = struct {
    base: [32]u8,
    first: usize,
    removed: usize,
    insert: []const u8,

    pub fn between(old: []const u8, next: []const u8) Patch {
        const n = @min(old.len, next.len);
        var first: usize = 0;
        while (first < n and old[first] == next[first]) first += 1;
        while (first > 0 and !boundary(next, first)) first -= 1;
        var suffix: usize = 0;
        while (suffix < n - first and old[old.len - suffix - 1] == next[next.len - suffix - 1]) suffix += 1;
        while (suffix > 0 and !boundary(next, next.len - suffix)) suffix -= 1;
        return .{ .base = digest(old), .first = first, .removed = old.len - first - suffix, .insert = next[first .. next.len - suffix] };
    }

    pub fn verify(self: Patch, old: []const u8) !void {
        if (!std.mem.eql(u8, &self.base, &digest(old))) return error.FileChanged;
    }

    pub fn apply(self: Patch, a: Allocator, old: []const u8) ![]const u8 {
        try self.verify(old);
        if (self.first > old.len or self.removed > old.len - self.first or !boundary(old, self.first) or !boundary(old, self.first + self.removed))
            return error.InvalidPatch;
        if (old.len - self.removed + self.insert.len > files.max_bytes) return error.FileTooLarge;
        return std.mem.concat(a, u8, &.{ old[0..self.first], self.insert, old[self.first + self.removed ..] });
    }
};

pub fn encode(a: Allocator, value: anytype) ![]const u8 {
    const encoded = try std.json.Stringify.valueAlloc(a, value, .{ .emit_null_optional_fields = false });
    if (encoded.len > max_frame) return error.FrameTooLarge;
    return encoded;
}

pub fn decode(comptime T: type, a: Allocator, frame: []const u8) !T {
    if (frame.len == 0 or frame.len > max_frame) return error.FrameTooLarge;
    return std.json.parseFromSliceLeaky(T, a, frame, .{}) catch return error.InvalidAgentResponse;
}

pub fn send(link: anytype, a: Allocator, value: anytype) !void {
    const data = try encode(a, value);
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(data.len), .big);
    try link.write(&len);
    try link.write(data);
}

pub fn receive(comptime T: type, link: anytype, a: Allocator) !T {
    var length: [4]u8 = undefined;
    try link.exact(&length);
    const len = std.mem.readInt(u32, &length, .big);
    if (len > max_frame or len == 0) return error.FrameTooLarge;
    const bytes = try a.alloc(u8, len);
    try link.exact(bytes);
    return decode(T, a, bytes);
}

test "incremental edits preserve UTF-8, detect conflicts and reject invalid ranges" {
    const t = std.testing;
    const values = [_][]const u8{ "", "周一", "周二", "初雪 🌟", "x\n", "x\r\n", "🌟星空🌃", "世界", "abcd" };
    for (values) |old| for (values) |new| {
        const patch = Patch.between(old, new);
        try t.expect(std.unicode.utf8ValidateSlice(patch.insert));
        const applied = try patch.apply(t.allocator, old);
        defer t.allocator.free(applied);
        try t.expectEqualStrings(new, applied);
        try t.expectError(error.FileChanged, patch.apply(t.allocator, "changed elsewhere"));
    };
    var invalid = Patch.between("old", "new");
    invalid.removed = std.math.maxInt(usize);
    try t.expectError(error.InvalidPatch, invalid.apply(t.allocator, "old"));
}

test "unchanged trees need no entries, a middle insertion preserves the suffix" {
    const t = std.testing;
    const old = [_]files.Entry{ .{ .path = "a", .folder = false }, .{ .path = "b", .folder = false } };
    const next = [_]files.Entry{ old[0], .{ .path = "ab", .folder = false }, old[1] };
    try t.expectEqual(0, Delta.between(&old, .{ .items = &old }).insert.len);
    const change = Delta.between(&old, .{ .items = &next });
    try t.expectEqual(1, change.insert.len);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const result = try change.apply(arena.allocator(), &old);
    try t.expectEqualDeep(@as([]const files.Entry, &next), result.items);
}
