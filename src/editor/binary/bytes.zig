//! Always validate the enclosing record before reading its fields. Keep
//! offsets wide until a range is known to fit the file.
const std = @import("std");
const Endian = std.builtin.Endian;

pub fn part(data: []const u8, offset: u64, size: u64) ?[]const u8 {
    if (offset > data.len or size > data.len - offset) return null;
    return data[@intCast(offset)..][0..@intCast(size)];
}

pub fn read(comptime T: type, data: []const u8, at: usize, endian: Endian) T {
    return std.mem.readInt(T, data[at..][0..@sizeOf(T)], endian);
}

pub fn word(data: []const u8, at: usize, wide: bool, endian: Endian) u64 {
    return if (wide) read(u64, data, at, endian) else read(u32, data, at, endian);
}
