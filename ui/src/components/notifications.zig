//! Session-only history for the status bar. Keeping the payload in a fixed
//! ring lets error reporting work even when allocating memory has failed.
const translate = @import("../messages.zig").tr;
const std = @import("std");
const api = @import("win").api;
const ui = @import("controls.zig");
const rect = ui.rect;
const History = @This();
const i18n = @import("../i18n.zig");
pub const capacity = 32;

/// Optional hand-off from reusable controls to the host's notification windows.
/// Text is borrowed only for this call and can include a tool's diagnostic.
pub const Sink = struct {
    context: *anyopaque,
    deliver: *const fn (*anyopaque, bool, i18n.Message) void,

    pub fn send(self: Sink, failed: bool, message: i18n.Message) void {
        self.deliver(self.context, failed, message);
    }
};

const Buffer = struct {
    data: [2048]u8 = undefined,
    len: usize = 0,

    fn write(self: *Buffer, comptime fmt: []const u8, args: anytype) void {
        var writer = std.Io.Writer.fixed(&self.data);
        writer.print(fmt, args) catch {
            const dots = "…";
            var cut = @min(self.data.len - dots.len, writer.end);
            while (cut > 0 and cut < writer.end and self.data[cut] & 0xc0 == 0x80) cut -= 1;
            @memcpy(self.data[cut..][0..dots.len], dots);
            writer.end = cut + dots.len;
        };
        self.len = writer.end;
    }
};

pub const Message = struct {
    texts: std.EnumArray(i18n.Language, Buffer) = .initFill(.{}),
    failed: bool = false,
    time: [8]u8 = undefined,

    pub fn format(self: *Message, failed: bool, comptime fmt: []const u8, args: anytype) void {
        // Clear stale translations when this history slot is reused.
        for (&self.texts.values) |*buf| buf.len = 0;
        self.texts.getPtr(i18n.source_language).write(fmt, args);
        self.failed = failed;
    }

    pub fn text(self: *const Message) []const u8 {
        const translated = self.texts.getPtrConst(i18n.language());
        const active = if (translated.len != 0) translated else self.texts.getPtrConst(i18n.source_language);
        return active.data[0..active.len];
    }
};

items: [capacity]Message = undefined,
next: usize = 0,
count: usize = 0,
unread: usize = 0,
first: usize = 0,

fn now() [8]u8 {
    var clock: api.SYSTEMTIME = undefined;
    api.GetLocalTime(&clock);
    var stamp: [8]u8 = undefined;
    _ = std.fmt.bufPrint(&stamp, "{d:0>2}:{d:0>2}:{d:0>2}", .{ clock.wHour, clock.wMinute, clock.wSecond }) catch unreachable;
    return stamp;
}

pub fn push(self: *History, failed: bool, comptime fmt: []const u8, args: anytype) []const u8 {
    return self.pushAt(now(), failed, fmt, args);
}

/// Copy borrowed captions as literal text, including braces from external tools.
pub fn pushText(self: *History, failed: bool, value: i18n.Message) *const Message {
    const msg = &self.items[self.next];
    const source = value.get(i18n.source_language);
    _ = self.push(failed, "{s}", .{source});
    for (i18n.languages) |lang| {
        if (lang != i18n.source_language and !std.mem.eql(u8, source, value.get(lang)))
            msg.texts.getPtr(lang).write("{s}", .{value.get(lang)});
    }
    return msg;
}

/// Store each rendering at submission. A language change can update existing
/// popups and history without retaining references to transient arguments.
pub fn pushLocalized(self: *History, failed: bool, comptime pattern: i18n.Message, args: anytype) *const Message {
    return self.pushLocalizedAt(now(), failed, pattern, args);
}

pub fn pushLocalizedAt(self: *History, stamp: [8]u8, failed: bool, comptime pattern: i18n.Message, args: anytype) *const Message {
    const msg = &self.items[self.next];
    const source = comptime pattern.get(i18n.source_language);
    _ = self.pushAt(stamp, failed, source, args);
    inline for (i18n.languages) |lang| {
        if (comptime !std.mem.eql(u8, source, pattern.get(lang)))
            msg.texts.getPtr(lang).write(pattern.get(lang), args);
    }
    return msg;
}

/// The caller can supply its own clock. Returned text is borrowed until
/// this ring slot is reused.
pub fn pushAt(self: *History, stamp: [8]u8, failed: bool, comptime fmt: []const u8, args: anytype) []const u8 {
    const msg = &self.items[self.next];
    msg.time = stamp;
    msg.format(failed, fmt, args);
    self.next = (self.next + 1) % capacity;
    self.count = @min(self.count + 1, capacity);
    self.unread = @min(self.unread + 1, self.count);
    if (self.first > 0) self.first = @min(self.first + 1, self.count - 1);
    return msg.text();
}

pub fn at(self: *const History, age: usize) *const Message {
    return &self.items[(self.next + capacity - 1 - age) % capacity];
}

pub fn latest(self: *const History) ?[]const u8 {
    return if (self.count == 0) null else self.at(0).text();
}

pub fn clear(self: *History) void {
    self.next = 0;
    self.count = 0;
    self.first = 0;
    self.unread = 0;
}
pub fn scroll(self: *History, up: bool) void {
    self.first = if (up) self.first -| 1 else @min(self.first + 1, self.count -| 1);
}

pub fn Actions(comptime Action: type) type {
    return struct { block: Action, clear: Action, dismiss: Action, copy_error: ?*const fn (usize) Action = null };
}

pub fn paint(self: *History, c: anytype, inset: f32, offset: f32, actions: Actions(@TypeOf(c).ActionType)) !ui.Rect {
    const colors = c.colors();
    const width = @min(398, @max(1, c.clip.width - 16));
    const available = @max(1, c.clip.height - inset - 16);
    const step = 50;
    const rows: usize = @min(6, self.count, @max(1, ui.index(@max(1, available - 47) / step)));
    self.first = @min(self.first, self.count - rows);
    if (self.first == 0) self.unread = 0;
    const h = @min(available, if (rows == 0) @as(f32, 119) else 47 + step * ui.f(rows));
    const box = rect(ui.right(c.clip) - width - 8, ui.bottom(c.clip) - inset - 8 - h + offset, width, h);
    try c.popup(box);
    _ = try c.hit(box, actions.block, "");
    const x = box.x + 13;
    const end = ui.right(box);
    try c.icon(rect(x, box.y, 18, 40), .bell, 16, c.list.theme.iconColor(.bell));
    try c.strong(rect(x + 26, box.y, 92, 40), translate(.notifications), 14, colors.ink);
    if (self.count > 0) {
        try c.code(rect(x + 36 + c.font(.strong, 14).width(translate(.notifications)), box.y, 35, 40), try c.format("{d}", .{self.count}), 11.9, colors.muted);
        const clear_button = rect(end - 87, box.y + 8, 44, 24);
        const top = try c.buttonFace(clear_button, actions.clear, translate(.clear_all_notifications), .{ .profile = .button, .travel = 1.6 });
        try c.center(top, translate(.clear), 12, colors.ink);
    }
    try c.flatTool(rect(end - 35, box.y + 7, 26, 26), actions.dismiss, .close, translate(.close_esc), false);
    try c.hline(box.x + 1, box.y + 40, width - 2, colors.edge);
    if (rows == 0) {
        try c.center(rect(box.x, box.y + 40, width, h - 40), translate(.no_notifications), 12.5, colors.muted);
        return box;
    }
    const body = c.clipped(rect(box.x, box.y + 41, width, h - 42));
    var highlight = body.listHighlight(@src(), .{ .gap = 2 });
    for (0..rows) |i| {
        const msg = self.at(self.first + i);
        const y = box.y + 43 + ui.f(i) * step;
        if (i != 0) try body.hline(x, y, width - 26, colors.line);
        highlight.track(rect(x - 6, y + 1, width - 14, step - 2));
        const can_copy = msg.failed and actions.copy_error != null;
        const action = if (can_copy) actions.copy_error.?(self.first + i) else actions.block;
        const heat = try body.hit(rect(x, y, width - 26, step), action, msg.text());
        if (can_copy) try body.icon(rect(end - 121, y + 4, 22, 20), .copy, 13, ui.mix(colors.muted, colors.ink, heat));
        const color = if (msg.failed) colors.red else colors.sky;
        try body.icon(rect(x, y + 5, 17, 19), if (msg.failed) .error_circle else .info, 15, color);
        try body.label(rect(x + 25, y + 5, 63, 19), if (msg.failed) translate(.error_label) else translate(.message), 11.7, color);
        try body.text(rect(end - 92, y + 5, 76, 19), .{ .value = &msg.time, .face = .code, .color = colors.muted, .right = true, .size = 11.4 });
        const preview = std.mem.trimEnd(u8, std.mem.sliceTo(msg.text(), '\n'), "\r");
        try body.label(rect(x + 25, y + 23, width - 55, 22), preview, 12.3, colors.ink);
    }
    try highlight.paint();
    if (rows < self.count) {
        const thumb = step * ui.f(rows) * ui.f(rows) / ui.f(self.count);
        try body.fill(rect(end - 5, box.y + 43 + thumb * ui.f(self.first) / ui.f(rows), 3, thumb), body.scrollThumb(0, false), 2);
    }
    return box;
}

test "localized notifications survive a language change and ring reuse" {
    const t = std.testing;
    const initial = i18n.language();
    defer i18n.setLanguage(initial);
    var history: History = .{};
    i18n.setLanguage(.zh);
    const message = history.pushLocalizedAt("10:30:00".*, false, .init(.{ .zh = "已保存 {s}", .en = "Saved {s}" }), .{"设置.zig"});
    try t.expectEqualStrings("已保存 设置.zig", message.text());
    i18n.setLanguage(.en);
    try t.expectEqualStrings("Saved 设置.zig", history.latest().?);
    for (0..capacity) |_| _ = history.pushAt("00:00:00".*, true, "终端", .{});
    try t.expectEqualStrings("终端", history.latest().?);
}

test "recent notices remain ordered when the ring fills and clear resets scrolling" {
    const t = std.testing;
    var history: History = .{};
    for (0..capacity + 3) |i| _ = history.pushAt("10:20:30".*, i == 3, "{d}", .{i});
    try t.expectEqual(capacity, history.count);
    try t.expectEqual(capacity, history.unread);
    try t.expectEqualStrings("34", history.at(0).text());
    try t.expectEqualStrings("3", history.at(capacity - 1).text());
    try t.expect(history.at(capacity - 1).failed);
    history.scroll(false);
    try t.expectEqual(1, history.first);
    history.clear();
    try t.expectEqual(0, history.first);
    try t.expectEqual(0, history.unread);
    try t.expectEqual(0, history.count);
    const words: [400][6]u8 = @splat("中文".*);
    const long = history.pushAt("10:20:30".*, false, "已保存   {s}", .{std.mem.asBytes(&words)});
    try t.expect(std.unicode.utf8ValidateSlice(long));
    try t.expect(std.mem.startsWith(u8, long, "已保存"));
    try t.expect(std.mem.endsWith(u8, long, "…"));
}
