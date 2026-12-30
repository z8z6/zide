//! Zide's process-wide allocation policy. Limits cover all working layers
//! and native windows combined. No memory is preallocated for a ceiling.
const std = @import("std");
const Memory = @import("zide_ui").Memory;
const Vulkan = @import("vulkan");

const MiB = 1024 * 1024;
pub const limits = Memory.Budgets.init(.{
    .permanent = 256 * MiB,
    .frame = 256 * MiB,
    .workspace = 2048 * MiB,
    .document = 2048 * MiB,
    .scratch = 512 * MiB,
    .cache = 512 * MiB,
    .background = 1024 * MiB,
    .gpu = 4096 * MiB,
});

/// Non-owning view of the device, valid only for the lifetime of the host.
/// Context.forWindow inherits the tracker when a panel is detached.
pub fn device(gpu: *const Vulkan.Context, manager: *Memory) Vulkan.Context {
    var view = gpu.*;
    view.host_allocator = manager.allocator(.permanent);
    view.memory_tracker = .{ .ctx = manager, .reserve = reserve, .finish = finish, .release = release };
    return view;
}

fn memory(ctx: *anyopaque) *Memory {
    return @ptrCast(@alignCast(ctx));
}
fn reserve(ctx: *anyopaque, size: usize, ra: usize) bool {
    return memory(ctx).reserveDevice(size, ra);
}
fn finish(ctx: *anyopaque, size: usize, success: bool, ra: usize) void {
    memory(ctx).finishDevice(size, success, ra);
}
fn release(ctx: *anyopaque, size: usize) void {
    memory(ctx).freeDevice(size);
}
