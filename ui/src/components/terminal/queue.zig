//! Each pipe has exactly one producer and one consumer. Publishing an index
//! transfers ownership of the bytes between the UI and its pipe thread.
const std = @import("std");

pub fn Ring(comptime capacity: usize) type {
    comptime std.debug.assert(std.math.isPowerOfTwo(capacity));
    return struct {
        const Self = @This();
        data: [capacity]u8 = undefined,
        read: std.atomic.Value(usize) = .init(0),
        written: std.atomic.Value(usize) = .init(0),

        pub fn space(self: *Self) usize {
            return capacity - (self.written.load(.monotonic) -% self.read.load(.acquire));
        }
        pub fn push(self: *Self, bytes: []const u8) bool {
            if (self.space() < bytes.len) return false;
            const w = self.written.load(.monotonic);
            const start = w % capacity;
            const first = @min(capacity - start, bytes.len);
            @memcpy(self.data[start..][0..first], bytes[0..first]);
            @memcpy(self.data[0 .. bytes.len - first], bytes[first..]);
            self.written.store(w +% bytes.len, .release);
            return true;
        }
        pub fn pop(self: *Self, bytes: []u8) usize {
            const r = self.read.load(.monotonic);
            const size = @min(bytes.len, self.written.load(.acquire) -% r);
            if (size == 0) return 0;
            const start = r % capacity;
            const first = @min(capacity - start, size);
            @memcpy(bytes[0..first], self.data[start..][0..first]);
            @memcpy(bytes[first..size], self.data[0 .. size - first]);
            self.read.store(r +% size, .release);
            return size;
        }
    };
}
test "pipe queue preserves byte order across wrap and rejects partial writes" {
    var q: Ring(8) = .{};
    var bytes: [8]u8 = undefined;
    try std.testing.expect(q.push("abcdef"));
    try std.testing.expect(!q.push("ghi"));
    try std.testing.expectEqual(5, q.pop(bytes[0..5]));
    try std.testing.expect(q.push("ghijklm"));
    try std.testing.expectEqual(8, q.pop(&bytes));
    try std.testing.expectEqualStrings("fghijklm", &bytes);
    try std.testing.expectEqual(0, q.pop(&bytes));
}
