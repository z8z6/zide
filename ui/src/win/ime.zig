//! One cached insertion point per HWND. Windows shares the native caret
//! and often the input context between windows on the same GUI thread.
const std = @import("std");
const win = @import("bindings");
const Ime = @This();
const Allocator = std.mem.Allocator;
const inline_units = 128;

/// A preedit lives with the HWND. A committed clause lives on the dispatch
/// stack, so a reentrant notification cannot overwrite it. Neither buffer
/// stores a slice into itself and both can be moved.
pub const Text = struct {
    small: [inline_units * 3]u8 = undefined,
    len: usize = 0,
    overflow: []u8 = &.{},

    fn bytes(self: *const Text) []const u8 {
        return if (self.overflow.len != 0) self.overflow else self.small[0..self.len];
    }

    pub fn clear(self: *Text, a: Allocator) void {
        a.free(self.overflow);
        self.overflow = &.{};
        self.len = 0;
    }

    fn assign(self: *Text, a: Allocator, units: []const u16) !void {
        if (units.len > inline_units) {
            const long = try std.unicode.utf16LeToUtf8Alloc(a, units);
            self.clear(a);
            self.overflow = long;
            return;
        }
        // Invalid UTF-16 must leave the previous composition intact.
        var temp: [inline_units * 3]u8 = undefined;
        const len = try std.unicode.utf16LeToUtf8(&temp, units);
        self.clear(a);
        @memcpy(self.small[0..len], temp[0..len]);
        self.len = len;
    }
};

/// Only the focused text editor opts in. Never deliver a late result to
/// a different document, selection, or revision.
pub const Target = struct {
    context: usize,
    document: u64,
    revision: u64,
    caret: usize,
    anchor: usize,
};

pub const Preedit = struct {
    text: []const u8,
    cursor: usize, // UTF-8 byte boundary, not a UTF-16 code unit index.
};

area: ?win.RECT = null,
native_height: i32 = 0,
target: ?Target = null,
active: bool = false,
allocator: Allocator = std.heap.smp_allocator,
pending: Text = .{},
cursor: usize = 0,

pub fn preview(self: *const Ime) ?Preedit {
    if (!self.active or self.pending.bytes().len == 0) return null;
    return .{ .text = self.pending.bytes(), .cursor = self.cursor };
}

pub fn setTarget(self: *Ime, hwnd: win.HWND, target: ?Target) void {
    if (std.meta.eql(self.target, target)) return;
    if (self.active) self.cancel(hwnd);
    self.target = target;
}

pub fn begin(self: *Ime) bool {
    if (self.target == null) return false;
    self.active = true;
    return true;
}

fn clear(self: *Ime) void {
    self.pending.clear(self.allocator);
    self.cursor = 0;
}

pub fn finish(self: *Ime) void {
    self.clear();
    self.active = false;
}

pub fn cancel(self: *Ime, hwnd: win.HWND) void {
    if (!self.active) return;
    self.finish();
    const context = win.ImmGetContext(hwnd) orelse return;
    defer _ = win.ImmReleaseContext(hwnd, context);
    _ = win.ImmNotifyIME(context, win.NI_COMPOSITIONSTR, win.CPS_CANCEL, 0);
}

/// A real Enter key can reach the application when the IME has not
/// translated it into VK_PROCESSKEY. Let the IME choose the result.
pub fn complete(self: *Ime, hwnd: win.HWND) void {
    if (!self.active) return;
    const context = win.ImmGetContext(hwnd) orelse return;
    defer _ = win.ImmReleaseContext(hwnd, context);
    _ = win.ImmNotifyIME(context, win.NI_COMPOSITIONSTR, win.CPS_COMPLETE, 0);
}

fn readText(self: *Ime, context: win.HIMC, index: win.DWORD, text: *Text) !void {
    const bytes = win.ImmGetCompositionStringW(context, index, null, 0);
    if (bytes == 0) return text.clear(self.allocator);
    if (bytes < 0 or @mod(bytes, 2) != 0) return error.InvalidComposition;
    const count: usize = @intCast(@divExact(bytes, 2));
    var stack: [inline_units]u16 = undefined;
    const buf = if (count <= stack.len) stack[0..count] else try self.allocator.alloc(u16, count);
    defer if (count > stack.len) self.allocator.free(buf);
    const got = win.ImmGetCompositionStringW(context, index, buf.ptr, @intCast(bytes));
    if (got != bytes) return error.InvalidComposition;
    try text.assign(self.allocator, buf);
}

fn cursorByte(text: []const u8, units: i32) usize {
    if (units < 0) return text.len;
    var left = units;
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    while (left > 0) {
        const start = it.i;
        const cp = it.nextCodepoint() orelse break;
        left -= if (cp > 0xffff) @as(i32, 2) else 1;
        if (left < 0) return start;
    }
    return it.i;
}

/// Copy the transient UTF-16 text and keep the caret at a UTF-8 boundary.
pub fn setPreedit(self: *Ime, units: []const u16, cursor_units: i32) !void {
    try self.pending.assign(self.allocator, units);
    self.cursor = cursorByte(self.pending.bytes(), cursor_units);
}

/// The same notification may commit a clause and start the next one.
/// The result belongs to the caller and is valid through event dispatch.
pub fn readComposition(self: *Ime, hwnd: win.HWND, flags: usize, committed: *Text) ![]const u8 {
    if (flags == 0) {
        self.clear();
        return &.{};
    }
    const context = win.ImmGetContext(hwnd) orelse return error.MissingInputContext;
    defer _ = win.ImmReleaseContext(hwnd, context);
    if (flags & win.GCS_RESULTSTR != 0) {
        try self.readText(context, win.GCS_RESULTSTR, committed);
        self.clear();
    }
    const result = committed.bytes();
    if (flags & win.GCS_COMPSTR != 0) {
        self.readText(context, win.GCS_COMPSTR, &self.pending) catch |err| {
            if (result.len != 0) return result;
            return err;
        };
    }
    if (flags & (win.GCS_COMPSTR | win.GCS_CURSORPOS) != 0)
        self.cursor = cursorByte(self.pending.bytes(), win.ImmGetCompositionStringW(context, win.GCS_CURSORPOS, null, 0));
    return result;
}

pub fn update(self: *Ime, hwnd: win.HWND, area: ?win.RECT) void {
    if (std.meta.eql(self.area, area)) return;
    self.area = area;
    if (area == null) return self.release();
    self.refresh(hwnd);
}

pub fn release(self: *Ime) void {
    if (self.native_height == 0) return;
    self.native_height = 0;
    _ = win.DestroyCaret();
}

/// Both IMM forms use client pixels. The system also exposes the hidden
/// caret to input methods that query the active window's insertion point.
pub fn refresh(self: *Ime, hwnd: win.HWND) void {
    const r = self.area orelse return;
    if (win.GetFocus() != hwnd) return;

    const height = r.bottom - r.top;
    if (self.native_height != height) {
        self.release();
        if (win.CreateCaret(hwnd, null, 1, height) != 0) self.native_height = height;
    }
    if (self.native_height != 0) _ = win.SetCaretPos(r.left, r.top);

    const context = win.ImmGetContext(hwnd) orelse return;
    defer _ = win.ImmReleaseContext(hwnd, context);
    var composition: win.COMPOSITIONFORM = .{
        .dwStyle = win.CFS_POINT,
        .ptCurrentPos = .{ .x = r.left, .y = r.top },
        .rcArea = .{},
    };
    if (!self.active) _ = win.ImmSetCompositionWindow(context, &composition);
    // Leave the current line free for the IME's composition string.
    var candidate: win.CANDIDATEFORM = .{
        .dwIndex = 0,
        .dwStyle = win.CFS_EXCLUDE,
        .ptCurrentPos = .{ .x = r.left, .y = r.top },
        .rcArea = r,
    };
    _ = win.ImmSetCandidateWindow(context, &candidate);
}

test "UTF-16 IME cursor stays on UTF-8 boundaries" {
    const t = std.testing;
    const sample = "中😀wen";
    try t.expectEqual(0, cursorByte(sample, 0));
    try t.expectEqual("中".len, cursorByte(sample, 1));
    try t.expectEqual("中".len, cursorByte(sample, 2));
    try t.expectEqual("中😀".len, cursorByte(sample, 3));
    try t.expectEqual(sample.len, cursorByte(sample, -1));
    try t.expectEqual(sample.len, cursorByte(sample, 99));
}

test "short IME input is allocation-free and overflow is released on the next edit" {
    const t = std.testing;
    var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    var ime = Ime{ .active = true, .allocator = failing.allocator() };
    defer ime.finish();
    try ime.setPreedit(&.{ '中', 0xd83d, 0xde00 }, 3);
    try t.expectEqualStrings("中😀", ime.preview().?.text);
    try t.expectEqual("中😀".len, ime.preview().?.cursor);
    try t.expectError(error.DanglingSurrogateHalf, ime.setPreedit(&.{ 'x', 0xd83d }, 1));
    try t.expectEqualStrings("中😀", ime.preview().?.text);
    const long: [inline_units + 1]u16 = @splat('文');
    try t.expectError(error.OutOfMemory, ime.setPreedit(&long, 1));
    try t.expectEqualStrings("中😀", ime.preview().?.text);
    ime.allocator = t.allocator;
    try ime.setPreedit(&long, 1);
    try t.expectEqual(long.len * 3, ime.preview().?.text.len);
    try ime.setPreedit(&.{'好'}, 1);
    try t.expectEqual(0, ime.pending.overflow.len);
    try t.expectEqualStrings("好", ime.preview().?.text);
}
