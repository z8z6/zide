//! Optional per-presenter GPU duration. The existing frame fence protects
//! pool reuse. No wait flag and no extra queue/device waits in the render loop.
const vk = @import("bindings");
const Context = @import("context.zig");
const Timer = @This();
pool: vk.VkQueryPool = null,
mask: u64 = 0,
ns_per_tick: f32 = 0,
pending: bool = false,

pub fn init(gpu: *const Context) Timer {
    if (gpu.timestamp_bits == 0 or gpu.timestamp_bits > 64 or !(gpu.timestamp_period_ns > 0)) return .{};
    const info = vk.VkQueryPoolCreateInfo{ .sType = vk.VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO, .queryType = vk.VK_QUERY_TYPE_TIMESTAMP, .queryCount = 2 };
    var pool: vk.VkQueryPool = null;
    if (vk.vkCreateQueryPool(gpu.device, &info, null, &pool) != vk.VK_SUCCESS) return .{};
    return .{ .pool = pool, .mask = ~@as(u64, 0) >> @intCast(64 - gpu.timestamp_bits), .ns_per_tick = gpu.timestamp_period_ns };
}
pub fn deinit(self: Timer, device: vk.VkDevice) void {
    if (self.pool != null) vk.vkDestroyQueryPool(device, self.pool, null);
}
/// Call only after the fence of the previously submitted frame has signaled.
pub fn start(self: *Timer, device: vk.VkDevice, buf: vk.VkCommandBuffer) ?f32 {
    if (self.pool == null) return null;
    var ms: ?f32 = null;
    if (self.pending) {
        var samples: [2]u64 = undefined;
        if (vk.vkGetQueryPoolResults(device, self.pool, 0, 2, @sizeOf(@TypeOf(samples)), &samples, @sizeOf(u64), vk.VK_QUERY_RESULT_64_BIT) == vk.VK_SUCCESS) {
            const ticks: f64 = @floatFromInt((samples[1] -% samples[0]) & self.mask);
            ms = @floatCast(ticks * self.ns_per_tick / 1_000_000);
        }
    }
    vk.vkCmdResetQueryPool(buf, self.pool, 0, 2);
    vk.vkCmdWriteTimestamp(buf, vk.VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, self.pool, 0);
    return ms;
}
pub fn finish(self: *Timer, buf: vk.VkCommandBuffer) void {
    if (self.pool == null) return;
    vk.vkCmdWriteTimestamp(buf, vk.VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, self.pool, 1);
    self.pending = true;
}
