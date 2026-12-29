//! A reusable shortcut recorder. The host supplies the current and default
//! values and decides whether a candidate conflicts with another command.
//! No window handles, hotkey registration or application state are retained.
const translate = @import("../messages.zig").tr;
const std = @import("std");
const ui = @import("controls.zig");
const rect = ui.rect;
const Recorder = @This();

/// Windows virtual-key values, also usable in a headless UI build. Text input
/// and generated characters are deliberately separate from key presses.
pub const Chord = struct {
    key: u16 = 0,
    control: bool = false,
    alt: bool = false,
    shift: bool = false,

    pub const Buffer = [40]u8;
    // Wheel directions live outside the Win32 virtual-key range.
    pub const wheel_up = 0x100;
    pub const wheel_down = 0x101;
    const names = [_]struct { u16, []const u8 }{
        .{ 0x08, "Backspace" }, .{ 0x09, "Tab" },    .{ 0x0d, "Enter" },        .{ 0x20, "Space" },
        .{ 0x21, "PgUp" },      .{ 0x22, "PgDn" },   .{ 0x23, "End" },          .{ 0x24, "Home" },
        .{ 0x25, "Left" },      .{ 0x26, "Up" },     .{ 0x27, "Right" },        .{ 0x28, "Down" },
        .{ 0x2d, "Insert" },    .{ 0x2e, "Delete" }, .{ 0xba, ";" },            .{ 0xbb, "+" },
        .{ 0xbc, "," },         .{ 0xbd, "-" },      .{ 0xbe, "." },            .{ 0xbf, "/" },
        .{ 0xc0, "`" },         .{ 0xdb, "[" },      .{ 0xdc, "\\" },           .{ 0xdd, "]" },
        .{ 0xde, "'" },         .{ 0x6a, "Num *" },  .{ 0x6b, "Num +" },        .{ 0x6d, "Num -" },
        .{ 0x6e, "Num ." },     .{ 0x6f, "Num /" },  .{ wheel_up, "Wheel Up" }, .{ wheel_down, "Wheel Down" },
    };
    const keys = blk: {
        var table: [wheel_down + 1][]const u8 = @splat("");
        for (names) |item| table[item[0]] = item[1];
        for ('0'..'9' + 1) |n| table[n] = &.{n};
        for ('A'..'Z' + 1) |n| table[n] = &.{n};
        for (0..24) |n| table[0x70 + n] = std.fmt.comptimePrint("F{d}", .{n + 1});
        for (0..10) |n| table[0x60 + n] = std.fmt.comptimePrint("Num {d}", .{n});
        break :blk table;
    };

    pub fn fromKey(k: anytype) Chord {
        return .{ .key = k.virtual_key, .control = k.modifiers.control, .alt = k.modifiers.alt, .shift = k.modifiers.shift };
    }

    pub fn fromWheel(event: anytype) ?Chord {
        if (event.axis != .vertical or event.delta == 0) return null;
        const m = event.mouse.modifiers;
        return .{ .key = if (event.delta > 0) wheel_up else wheel_down, .control = m.control, .alt = m.alt, .shift = m.shift };
    }

    pub fn isWheel(self: Chord) bool {
        return self.key == wheel_up or self.key == wheel_down;
    }

    pub fn isModifier(self: Chord) bool {
        return switch (self.key) {
            0x10...0x12, 0xa0...0xa5 => true,
            else => false,
        };
    }

    pub fn name(self: Chord) []const u8 {
        return if (self.key < keys.len) keys[self.key] else "";
    }

    pub fn caption(self: Chord, buf: *Buffer) []const u8 {
        if (self.key == 0) return "";
        return std.fmt.bufPrint(buf, "{s}{s}{s}{s}", .{
            if (self.control) "Ctrl + " else "",
            if (self.alt) "Alt + " else "",
            if (self.shift) "Shift + " else "",
            self.name(),
        }) catch unreachable;
    }

    /// Empty means explicitly unbound. A final + is the plus key.
    pub fn parse(value: []const u8) ?Chord {
        var text = std.mem.trim(u8, value, " ");
        if (text.len == 0) return .{};
        var result: Chord = .{};
        while (std.mem.findScalar(u8, text, '+')) |i| {
            if (i == 0) break;
            const tag = std.mem.trim(u8, text[0..i], " ");
            if (!result.control and std.ascii.eqlIgnoreCase(tag, "Ctrl")) {
                result.control = true;
            } else if (!result.alt and std.ascii.eqlIgnoreCase(tag, "Alt")) {
                result.alt = true;
            } else if (!result.shift and std.ascii.eqlIgnoreCase(tag, "Shift")) {
                result.shift = true;
            } else break;
            text = std.mem.trim(u8, text[i + 1 ..], " ");
        }
        if (text.len == 0) return null;
        for (keys, 0..) |label, code| {
            if (!std.ascii.eqlIgnoreCase(label, text)) continue;
            result.key = @intCast(code);
            return result;
        }
        return null;
    }

    pub fn eql(self: Chord, other: Chord) bool {
        return std.meta.eql(self, other);
    }
};

/// Match human-readable key labels with or without spaces around +.
pub fn compact(text: []const u8, buf: *Chord.Buffer) []const u8 {
    if (text.len > buf.len) return text;
    var len: usize = 0;
    for (text) |ch| {
        if (ch == ' ' or ch == '\t') continue;
        buf[len] = ch;
        len += 1;
    }
    return buf[0..len];
}
pub fn matches(label: []const u8, query: []const u8) bool {
    if (std.ascii.findIgnoreCase(label, query) != null) return true;
    if (label.len == 0 or std.mem.findScalar(u8, query, '+') == null) return false;
    var a: Chord.Buffer = undefined;
    var b: Chord.Buffer = undefined;
    return std.ascii.findIgnoreCase(compact(label, &a), compact(query, &b)) != null;
}

pub const Action = enum { record, clear, reset };
pub const Issue = enum { unsupported, reserved, conflict };
recording: bool = false,
held: Chord = .{},
issue: ?Issue = null,

pub fn begin(self: *Recorder) void {
    self.* = .{ .recording = true };
}
pub fn cancel(self: *Recorder) void {
    self.* = .{};
}
pub fn reject(self: *Recorder, issue: Issue) void {
    self.* = .{ .recording = true, .issue = issue };
}

/// Route key events here before normal shortcuts. A returned candidate
/// finishes recording unless the host rejects it and asks for another key.
pub fn input(self: *Recorder, event: anytype) ?Chord {
    if (!self.recording or event.action == .repeat) return null;
    const chord = Chord.fromKey(event);
    if (chord.isModifier()) {
        self.held = chord;
        self.held.key = 0;
        if (event.action == .press) self.issue = null;
        return null;
    }
    if (event.action == .release) return null;
    if (chord.key == 0x1b) {
        self.cancel();
        return null;
    }
    if (!chord.control and !chord.alt and !chord.shift and (chord.key == 0x08 or chord.key == 0x2e)) {
        self.cancel();
        return .{};
    }
    if (chord.name().len == 0) {
        self.reject(.unsupported);
        return null;
    }
    self.cancel();
    return chord;
}

pub fn inputWheel(self: *Recorder, event: anytype) ?Chord {
    if (!self.recording) return null;
    const chord = Chord.fromWheel(event) orelse return null;
    self.cancel();
    return chord;
}

pub fn Actions(comptime A: type) type {
    return struct { record: A, clear: A, reset: A };
}

/// A pressed modifier is previewed as a keycap. The two trailing buttons
/// clear the binding or restore the default supplied by the host.
pub fn paint(self: *const Recorder, canvas: anytype, bounds: ui.Rect, value: Chord, default: Chord, conflict: ?[]const u8, actions: Actions(@TypeOf(canvas).ActionType)) !void {
    const c = canvas.clipped(bounds);
    if (c.clip.empty()) return;
    const colors = c.colors();
    const buttons = bounds.width >= 130;
    const box = rect(bounds.x, bounds.y, bounds.width - @as(f32, if (buttons) 56 else 0), bounds.height);
    const problem: ?[]const u8 = if (self.issue) |why| switch (why) {
        .unsupported => translate(.unsupported_key),
        .reserved => translate(.unavailable_try_another_key),
        .conflict => try c.formatText(@import("../i18n.zig").shared.message(.in_use_by), .{conflict orelse ""}),
    } else null;
    const hint = problem orelse if (self.recording) translate(.esc_to_cancel_backspace_to_clear) else translate(.click_to_record_a_shortcut);
    const interaction = try c.state(box, actions.record, hint);
    const heat = interaction.heat orelse 0;
    // The whole slot stays clickable, but only the individual keys have
    // a surface. Keyboard focus is expressed on the legends themselves.
    const inner = c.clipped(box);
    if (problem) |msg| {
        try inner.fittedTitle(box.inset(5), msg, 11.8, .ui, colors.red);
    } else if (self.recording and !self.held.control and !self.held.shift and !self.held.alt) {
        try inner.center(box, translate(.press_a_shortcut), 12, colors.ink);
    } else if (!self.recording and value.key == 0) {
        try inner.center(box, translate(.unassigned), 12, ui.mix(colors.muted, colors.ink, heat));
    } else {
        const chord = if (self.recording) self.held else value;
        const labels = [_][]const u8{
            if (chord.control) "Ctrl" else "",
            if (chord.alt) "Alt" else "",
            if (chord.shift) "Shift" else "",
            if (self.recording) "…" else chord.name(),
        };
        const font = c.font(.ui, 11.5);
        var width: f32 = -4;
        for (labels) |label| {
            if (label.len != 0) width += @ceil(font.width(label)) + 16;
        }
        if (width <= box.width - 8) {
            var x = ui.cx(box) - width * 0.5;
            for (labels, 0..) |label, i| {
                if (label.len == 0) continue;
                const cap = rect(x, ui.cy(box) - 10, @ceil(font.width(label)) + 12, 20);
                const held = self.recording and i < labels.len - 1;
                try (ui.Keycap{ .label = label }).paint(inner, cap, .{
                    .heat = if (held or interaction.focused) 1 else heat * 0.6,
                    .focused = interaction.focused,
                    .depression = if (held) 1 else if (self.recording) 0 else interaction.depression,
                });
                x += cap.width + 4;
            }
        } else {
            var buf: Chord.Buffer = undefined;
            const label = if (self.recording) translate(.press_a_shortcut) else value.caption(&buf);
            try inner.fittedTitle(box.inset(4), try c.scratch.dupe(u8, label), 11.5, .ui, colors.ink);
        }
    }
    if (buttons) {
        const clear = rect(ui.right(box) + 4, ui.cy(box) - 12, 24, 24);
        const reset = rect(ui.right(bounds) - 24, ui.cy(box) - 12, 24, 24);
        if (value.key != 0) try c.tool(clear, actions.clear, .close, translate(.clear_shortcut), false) else try c.icon(clear, .close, 14, colors.dim);
        if (!value.eql(default)) {
            var buf: Chord.Buffer = undefined;
            const label = if (default.key == 0) translate(.unassigned) else default.caption(&buf);
            try c.tool(reset, actions.reset, .undo, try c.format("{s}   {s}", .{ translate(.reset_shortcut), label }), false);
        } else try c.icon(reset, .undo, 14, colors.dim);
    }
}

test "shortcut captions round trip and modifiers do not commit text" {
    const t = std.testing;
    for ([_][]const u8{ "", "Ctrl + +", "Ctrl + Shift + Z", "Ctrl + Alt + /", "Alt + F10", "Num +", "PgDn", "F24", "Ctrl + Wheel Up", "Ctrl + Wheel Down" }) |text| {
        var buf: Chord.Buffer = undefined;
        try t.expectEqualStrings(text, Chord.parse(text).?.caption(&buf));
    }
    try t.expect(Chord.parse("Ctrl+Shift+Z").?.eql(Chord.parse("Shift + Ctrl + z").?));
    try t.expect(matches("Ctrl + Shift + K", "ctrl+shift+k"));
    try t.expect(matches("Ctrl+Shift+K", "Ctrl + Shift + K"));
    try t.expect(!matches("Ctrl + K", "Ctrl + Shift + K"));
    try t.expect(Chord.parse("Ctrl +") == null and Chord.parse("Ctrl + Ctrl + S") == null);
    const Event = struct {
        virtual_key: u16,
        modifiers: struct { control: bool = false, shift: bool = false, alt: bool = false } = .{},
        action: enum { press, repeat, release } = .press,
    };
    var field: Recorder = .{};
    field.begin();
    try t.expect(field.input(Event{ .virtual_key = 0x11, .modifiers = .{ .control = true } }) == null and field.held.control);
    try t.expect(field.input(Event{ .virtual_key = 'S', .action = .repeat }) == null);
    try t.expect(field.input(Event{ .virtual_key = 'S', .modifiers = .{ .control = true } }).?.eql(Chord.parse("Ctrl+S").?));
    try t.expect(!field.recording);
    field.reject(.conflict);
    try t.expect(field.input(Event{ .virtual_key = 0x1b }) == null and !field.recording);
    field.begin();
    try t.expectEqual(Chord{}, field.input(Event{ .virtual_key = 0x08 }).?);
}

test "recording lowers only the held modifier keys" {
    const t = std.testing;
    const Kit = ui.Toolkit(Action);
    var ctl = Kit.Controls{ .allocator = t.allocator };
    defer ctl.deinit();
    var list = @import("../draw_list.zig").List{ .allocator = t.allocator };
    defer list.deinit();
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const box = rect(0, 0, 256, 32);
    const c = Kit.Canvas{ .clip = box, .scale = 1, .list = &list, .controls = &ctl, .scratch = scratch.allocator(), .time = 0 };
    const field = Recorder{ .recording = true, .held = .{ .control = true, .shift = true } };
    try field.paint(c, box, .{}, .{}, null, .{ .record = .record, .clear = .clear, .reset = .reset });
    var count: usize = 0;
    for (list.commands.items) |cmd| {
        if (cmd.paint != .rectangle) continue;
        // No surrounding field or focus rectangle, even while recording.
        try t.expectEqual(.keycap, cmd.paint.rectangle.material);
        try t.expectEqual(@as(f32, if (count < 2) 1 else 0), cmd.paint.rectangle.detail[1]);
        count += 1;
    }
    try t.expectEqual(3, count);
}
