const std = @import("std");
const win = @import("bindings");

var error_buffer: [128]u8 = undefined;
var last_error: ?[*:0]const u8 = null;

pub fn lastError() ?[*:0]const u8 {
    return last_error;
}

pub fn win32Error(operation: []const u8) error{WindowFailed} {
    const message = std.fmt.bufPrintSentinel(
        &error_buffer,
        "{s} failed (0x{x:0>8}).",
        .{ operation, win.GetLastError() },
        0,
    ) catch "Win32 call failed.";
    last_error = message.ptr;
    win.OutputDebugStringA(message.ptr);
    return error.WindowFailed;
}

pub fn showError(message: [*:0]const u8) void {
    showErrorWithLabels(message, .{});
}

/// Allow a host to pass localized static labels without linking the renderer.
pub fn showErrorWithLabels(message: [*:0]const u8, labels: @import("failure.zig").Labels) void {
    win.OutputDebugStringA(message);
    @import("failure.zig").show(std.mem.span(message), labels) catch {
        // A window-system failure can make even the emergency surface unavailable.
        std.debug.print("Startup or rendering error: {s}\n", .{message});
    };
}
