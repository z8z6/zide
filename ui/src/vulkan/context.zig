const std = @import("std");
const vk = @import("bindings");
const win = @import("win").api;
const support = @import("support.zig");

const Context = @This();
const allocator = support.allocator;
const allocate = support.allocate;
const check = support.check;
const create = support.create;
const fail = support.fail;

instance: vk.VkInstance = null,
surface: vk.VkSurfaceKHR = null,
physical_device: vk.VkPhysicalDevice = null,
device: vk.VkDevice = null,
queue: vk.VkQueue = null,
queue_family: u32 = 0,
timestamp_bits: u32 = 0,
timestamp_period_ns: f32 = 0,
device_name: [vk.VK_MAX_PHYSICAL_DEVICE_NAME_SIZE]u8 = @splat(0),
owns_device: bool = true,
/// Optional host accounting. Child window contexts inherit both handles.
host_allocator: std.mem.Allocator = support.allocator,
memory_tracker: ?@import("memory.zig").Tracker = null,

pub fn init(application_name: [*:0]const u8, hinstance: win.HINSTANCE, hwnd: win.HWND) !Context {
    var self: Context = .{};
    errdefer self.deinit();

    const app = vk.VkApplicationInfo{
        .sType = vk.VK_STRUCTURE_TYPE_APPLICATION_INFO,
        .pApplicationName = application_name,
        .apiVersion = vk.VK_API_VERSION_1_3,
    };
    const instance_extensions = [_][*c]const u8{ vk.VK_KHR_SURFACE_EXTENSION_NAME, vk.VK_KHR_WIN32_SURFACE_EXTENSION_NAME };
    const instance_info = vk.VkInstanceCreateInfo{
        .sType = vk.VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
        .pApplicationInfo = &app,
        .enabledExtensionCount = instance_extensions.len,
        .ppEnabledExtensionNames = &instance_extensions,
    };
    self.instance = try create(vk.VkInstance, vk.vkCreateInstance, .{ &instance_info, null }, "vkCreateInstance");

    const surface_info = vk.VkWin32SurfaceCreateInfoKHR{
        .sType = vk.VK_STRUCTURE_TYPE_WIN32_SURFACE_CREATE_INFO_KHR,
        .hinstance = @ptrCast(hinstance),
        .hwnd = @ptrCast(hwnd),
    };
    self.surface = try create(vk.VkSurfaceKHR, vk.vkCreateWin32SurfaceKHR, .{ self.instance, &surface_info, null }, "vkCreateWin32SurfaceKHR");
    self.queue_family = try self.selectPhysicalDevice();
    const priority: f32 = 1;
    const queue_info = vk.VkDeviceQueueCreateInfo{
        .sType = vk.VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
        .queueFamilyIndex = self.queue_family,
        .queueCount = 1,
        .pQueuePriorities = &priority,
    };
    const features = vk.VkPhysicalDeviceDynamicRenderingFeatures{
        .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DYNAMIC_RENDERING_FEATURES,
        .dynamicRendering = vk.VK_TRUE,
    };
    const device_extensions = [_][*c]const u8{vk.VK_KHR_SWAPCHAIN_EXTENSION_NAME};
    const device_info = vk.VkDeviceCreateInfo{
        .sType = vk.VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
        .pNext = &features,
        .queueCreateInfoCount = 1,
        .pQueueCreateInfos = &queue_info,
        .enabledExtensionCount = device_extensions.len,
        .ppEnabledExtensionNames = &device_extensions,
    };
    self.device = try create(vk.VkDevice, vk.vkCreateDevice, .{ self.physical_device, &device_info, null }, "vkCreateDevice");
    vk.vkGetDeviceQueue(self.device, self.queue_family, 0, &self.queue);
    return self;
}

/// Share the logical device and queue, while keeping surface lifetimes local
/// to each HWND. All presentation and submission happen on the UI thread.
pub fn forWindow(self: *const Context, hinstance: win.HINSTANCE, hwnd: win.HWND) !Context {
    const info = vk.VkWin32SurfaceCreateInfoKHR{
        .sType = vk.VK_STRUCTURE_TYPE_WIN32_SURFACE_CREATE_INFO_KHR,
        .hinstance = @ptrCast(hinstance),
        .hwnd = @ptrCast(hwnd),
    };
    var view = self.*;
    view.owns_device = false;
    view.surface = try create(vk.VkSurfaceKHR, vk.vkCreateWin32SurfaceKHR, .{ self.instance, &info, null }, "vkCreateWin32SurfaceKHR");
    errdefer view.deinit();
    var supported: vk.VkBool32 = undefined;
    try check(vk.vkGetPhysicalDeviceSurfaceSupportKHR(view.physical_device, view.queue_family, view.surface, &supported), "vkGetPhysicalDeviceSurfaceSupportKHR");
    if (supported != vk.VK_TRUE) return fail("Surface cannot use the current presentation queue");
    return view;
}

// The caller releases device resources before destroying the context.
pub fn deinit(self: *Context) void {
    if (self.owns_device and self.device != null) vk.vkDestroyDevice(self.device, null);
    if (self.instance != null) {
        vk.vkDestroySurfaceKHR(self.instance, self.surface, null);
        if (self.owns_device) vk.vkDestroyInstance(self.instance, null);
    }
}

pub fn waitIdle(self: *const Context) !void {
    try check(vk.vkDeviceWaitIdle(self.device), "vkDeviceWaitIdle");
}

fn selectPhysicalDevice(self: *Context) !u32 {
    var count: u32 = 0;
    try check(vk.vkEnumeratePhysicalDevices(self.instance, &count, null), "vkEnumeratePhysicalDevices");
    const devices = try allocate(vk.VkPhysicalDevice, count);
    defer allocator.free(devices);
    if (count != 0) try check(vk.vkEnumeratePhysicalDevices(self.instance, &count, devices.ptr), "vkEnumeratePhysicalDevices");
    for (devices[0..count]) |device| {
        var properties: vk.VkPhysicalDeviceProperties = undefined;
        vk.vkGetPhysicalDeviceProperties(device, &properties);
        if (properties.apiVersion < vk.VK_API_VERSION_1_3) continue;

        var dynamic = vk.VkPhysicalDeviceDynamicRenderingFeatures{ .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DYNAMIC_RENDERING_FEATURES };
        var features = vk.VkPhysicalDeviceFeatures2{
            .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2,
            .pNext = &dynamic,
        };
        vk.vkGetPhysicalDeviceFeatures2(device, &features);
        if (dynamic.dynamicRendering == vk.VK_FALSE) continue;

        var extension_count: u32 = 0;
        try check(vk.vkEnumerateDeviceExtensionProperties(device, null, &extension_count, null), "vkEnumerateDeviceExtensionProperties");
        if (extension_count == 0) continue;
        const extensions = try allocate(vk.VkExtensionProperties, extension_count);
        defer allocator.free(extensions);
        try check(vk.vkEnumerateDeviceExtensionProperties(device, null, &extension_count, extensions.ptr), "vkEnumerateDeviceExtensionProperties");
        for (extensions[0..extension_count]) |extension| {
            if (std.mem.eql(u8, std.mem.sliceTo(&extension.extensionName, 0), vk.VK_KHR_SWAPCHAIN_EXTENSION_NAME)) break;
        } else continue;

        var family_count: u32 = 0;
        vk.vkGetPhysicalDeviceQueueFamilyProperties(device, &family_count, null);
        if (family_count == 0) continue;
        const families = try allocate(vk.VkQueueFamilyProperties, family_count);
        defer allocator.free(families);
        vk.vkGetPhysicalDeviceQueueFamilyProperties(device, &family_count, families.ptr);
        for (families[0..family_count], 0..) |family, index| {
            if (family.queueCount == 0 or family.queueFlags & vk.VK_QUEUE_GRAPHICS_BIT == 0) continue;
            var present: vk.VkBool32 = undefined;
            try check(vk.vkGetPhysicalDeviceSurfaceSupportKHR(device, @intCast(index), self.surface, &present), "vkGetPhysicalDeviceSurfaceSupportKHR");
            if (present == vk.VK_TRUE) {
                self.physical_device = device;
                self.timestamp_bits = family.timestampValidBits;
                self.timestamp_period_ns = properties.limits.timestampPeriod;
                self.device_name = properties.deviceName;
                return @intCast(index);
            }
        }
    }
    return fail("No Vulkan 1.3 device supports dynamic rendering and Win32 presentation on a graphics queue.");
}
