//! OS counters for the current process. Sampling is independent of the GUI
//! frame rate, and the CPU percentage is normalized to the whole machine.
const win = @import("bindings");
const std = @import("std");
const Usage = @This();

pub const Memory = struct {
    working_set: usize,
    peak_working_set: usize,
    private_commit: usize,
};
pub fn memory() ?Memory {
    var counters: win.PROCESS_MEMORY_COUNTERS_EX = .{ .cb = @sizeOf(win.PROCESS_MEMORY_COUNTERS_EX) };
    if (win.K32GetProcessMemoryInfo(win.GetCurrentProcess(), @ptrCast(&counters), counters.cb) == 0) return null;
    return .{ .working_set = counters.WorkingSetSize, .peak_working_set = counters.PeakWorkingSetSize, .private_commit = counters.PrivateUsage };
}
last_ms: ?u64 = null,
last_ticks: u64 = 0,
processors: u32 = 0,
fn ticks(time: win.FILETIME) u64 {
    return (@as(u64, time.dwHighDateTime) << 32) | time.dwLowDateTime;
}
pub fn cpu(self: *Usage, now_ms: u64) ?f32 {
    var birth: win.FILETIME = undefined;
    var end: win.FILETIME = undefined;
    var kernel: win.FILETIME = undefined;
    var user: win.FILETIME = undefined;
    if (win.GetProcessTimes(win.GetCurrentProcess(), &birth, &end, &kernel, &user) == 0) return null;
    const used = ticks(kernel) + ticks(user);
    defer {
        self.last_ms = now_ms;
        self.last_ticks = used;
    }
    const previous = self.last_ms orelse return null;
    if (previous >= now_ms) return null;
    if (self.processors == 0) self.processors = @max(1, win.GetActiveProcessorCount(win.ALL_PROCESSOR_GROUPS));
    const elapsed: f64 = @floatFromInt(now_ms - previous);
    const cpu_ticks: f64 = @floatFromInt(used -| self.last_ticks);
    const capacity: f64 = @floatFromInt(self.processors);
    return @floatCast(std.math.clamp(cpu_ticks / (elapsed * 100 * capacity), 0, 100));
}
