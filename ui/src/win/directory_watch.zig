//! Nonblocking directory change hint. Unsupported paths and failed watches
//! return null so clients can continue checking files on their own schedule.
const std = @import("std");
const api = @import("bindings");
const Watch = @This();

handle: api.HANDLE = null,

pub fn init(a: std.mem.Allocator, directory: []const u8) Watch {
    const wide = std.unicode.wtf8ToWtf16LeAllocZ(a, directory) catch return .{};
    defer a.free(wide);
    const changes = api.FILE_NOTIFY_CHANGE_FILE_NAME | api.FILE_NOTIFY_CHANGE_LAST_WRITE |
        api.FILE_NOTIFY_CHANGE_SIZE | api.FILE_NOTIFY_CHANGE_ATTRIBUTES;
    const handle = api.FindFirstChangeNotificationW(wide, 0, changes);
    return if (handle == std.os.windows.INVALID_HANDLE_VALUE) .{} else .{ .handle = handle };
}

pub fn deinit(self: *Watch) void {
    if (self.handle) |handle| _ = api.FindCloseChangeNotification(handle);
    self.handle = null;
}

pub fn poll(self: *Watch) ?bool {
    const handle = self.handle orelse return null;
    switch (api.WaitForSingleObject(handle, 0)) {
        api.WAIT_TIMEOUT => return false,
        // Rearm before the caller reads so an overlapping save is not lost.
        api.WAIT_OBJECT_0 => if (api.FindNextChangeNotification(handle) != 0) return true,
        else => {},
    }
    self.deinit();
    return null;
}
