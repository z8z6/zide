//! Remote host totals. The editor calculates CPU percent from two samples.
const std = @import("std");
const Stats = @import("protocol.zig").Stats;
const Memory = extern struct {
    length: u32 = @sizeOf(Memory),
    load: u32 = 0,
    total: u64 = 0,
    available: u64 = 0,
    page_total: u64 = 0,
    page_available: u64 = 0,
    virtual_total: u64 = 0,
    virtual_available: u64 = 0,
    extended: u64 = 0,
};
extern "kernel32" fn GlobalMemoryStatusEx(info: *Memory) callconv(.winapi) i32;
extern "kernel32" fn GetSystemTimes(idle: *u64, kernel: *u64, user: *u64) callconv(.winapi) i32;

pub fn sample(io: std.Io) !Stats {
    if (@import("builtin").os.tag == .windows) {
        var info: Memory = .{};
        var idle: u64 = 0;
        var kernel: u64 = 0;
        var user: u64 = 0;
        if (GlobalMemoryStatusEx(&info) == 0 or GetSystemTimes(&idle, &kernel, &user) == 0) return error.MetricsUnavailable;
        return .{ .idle_ticks = idle, .total_ticks = kernel + user, .total_memory = info.total, .available_memory = info.available };
    }
    var result = Stats{};
    var buf: [8192]u8 = undefined;
    const stat = try std.Io.Dir.cwd().openFile(io, "/proc/stat", .{});
    defer stat.close(io);
    const cpu = buf[0..try stat.readStreaming(io, &.{&buf})];
    var fields = std.mem.tokenizeAny(u8, cpu[0 .. std.mem.findScalar(u8, cpu, '\n') orelse cpu.len], " \t");
    _ = fields.next();
    for (0..8) |i| {
        const value = try std.fmt.parseInt(u64, fields.next() orelse break, 10);
        result.total_ticks += value;
        if (i == 3 or i == 4) result.idle_ticks += value;
    }
    const mem = try std.Io.Dir.cwd().openFile(io, "/proc/meminfo", .{});
    defer mem.close(io);
    var rows = std.mem.splitScalar(u8, buf[0..try mem.readStreaming(io, &.{&buf})], '\n');
    while (rows.next()) |row| {
        var it = std.mem.tokenizeAny(u8, row, ": \t");
        const key = it.next() orelse continue;
        if (std.mem.eql(u8, key, "MemTotal")) result.total_memory = 1024 * try std.fmt.parseInt(u64, it.next() orelse continue, 10);
        if (std.mem.eql(u8, key, "MemAvailable")) result.available_memory = 1024 * try std.fmt.parseInt(u64, it.next() orelse continue, 10);
    }
    return result;
}
