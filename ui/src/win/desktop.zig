const std = @import("std");
const win = @import("bindings");
const Window = @import("window.zig");

const Allocator = std.mem.Allocator;
pub const TextWriter = *const fn (*Window, Allocator, []const u8) anyerror!void;

fn nativeText(a: Allocator, value: []const u8) ![]u8 {
    const normalized = if (std.mem.find(u8, value, "\r\n") != null) try std.mem.replaceOwned(u8, a, value, "\r\n", "\n") else null;
    defer if (normalized) |text| a.free(text);
    return std.mem.replaceOwned(u8, a, normalized orelse value, "\n", "\r\n");
}

test "mixed clipboard line endings are converted exactly once" {
    const text = try nativeText(std.testing.allocator, "错误\r\nline 2\nline 3");
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("错误\r\nline 2\r\nline 3", text);
}

pub fn putText(window: *Window, a: Allocator, value: []const u8) !void {
    const native = try nativeText(a, value);
    defer a.free(native);
    const units = try std.unicode.utf8ToUtf16LeAllocZ(a, native);
    defer a.free(units);
    const block = win.GlobalAlloc(win.GMEM_MOVEABLE, (units.len + 1) * 2) orelse return error.ClipboardFailed;
    errdefer _ = win.GlobalFree(block);
    const data: [*]u16 = @ptrCast(@alignCast(win.GlobalLock(block) orelse return error.ClipboardFailed));
    @memcpy(data[0 .. units.len + 1], units.ptr[0 .. units.len + 1]);
    _ = win.GlobalUnlock(block);
    if (win.OpenClipboard(window.hwnd) == 0) return error.ClipboardBusy;
    defer _ = win.CloseClipboard();
    if (win.EmptyClipboard() == 0 or win.SetClipboardData(win.CF_UNICODETEXT, block) == null) return error.ClipboardFailed;
}

pub fn getText(window: *Window, a: Allocator) ![]u8 {
    if (win.OpenClipboard(window.hwnd) == 0) return error.ClipboardBusy;
    defer _ = win.CloseClipboard();
    const block = win.GetClipboardData(win.CF_UNICODETEXT) orelse return error.NoClipboardText;
    const len = win.GlobalSize(block) / 2;
    if (len > 4 * 1024 * 1024 + 1) return error.FileTooLarge;
    const data: [*]const u16 = @ptrCast(@alignCast(win.GlobalLock(block) orelse return error.ClipboardFailed));
    defer _ = win.GlobalUnlock(block);
    return std.unicode.utf16LeToUtf8Alloc(a, std.mem.sliceTo(data[0..len], 0));
}
