//! Exercise actual Win32 messages, the editor hit map and the Vulkan frame.
//! A disposable copy keeps the original translation catalog and profile intact.
const std = @import("std");
const App = @import("../workbench/app.zig");
const api = @import("win").api;
const events = @import("input.zig");
const capture = @import("frame_capture.zig");
const scenario = @import("scenario.zig").spec(.reflection);
var stage: usize = 0;
var next: f32 = 0;
var original: u64 = 0;

pub fn prepare(proc: std.process.Init) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(proc.io, scenario.base ++ "/project");
    try cwd.createDirPath(proc.io, scenario.state ++ "/config");
    const src = try cwd.readFileAlloc(proc.io, "ui/src/i18n.zig", proc.arena.allocator(), .limited(512 * 1024));
    try cwd.writeFile(proc.io, .{ .sub_path = scenario.entry.?, .data = src });
    try cwd.writeFile(proc.io, .{ .sub_path = scenario.state ++ "/config/preferences.json", .data = "{}" });
}

fn visible(s: *App.Surface, needle: []const u8) bool {
    for (s.list.commands.items) |cmd| {
        if (cmd.paint != .text or cmd.paint.text.face != .editor or cmd.paint.text.size < 13) continue;
        if (std.mem.eql(u8, cmd.paint.text.value, needle)) return true;
    }
    return false;
}

pub fn exercise(app: *App) !void {
    if (app.time() < next) return;
    const s = &app.desk.main;
    const doc = app.layer.ws.doc();
    const at = std.mem.find(u8, doc.text(), "@field(fields, name)") orelse return error.MissingExample;
    errdefer std.debug.print("Alt preview failed at stage {d}, focused={} held={}\n", .{ stage, s.focused, app.alt_preview_held });
    switch (stage) {
        0 => {
            app.sound.enabled = false;
            try app.command(.layout_reset);
            app.selectItem(.doc(0));
            try events.send(s, .focus_gained);
            original = doc.revision;
            doc.move(at, false);
            doc.center_on_jump = true;
        },
        1 => {
            if (!visible(s, "@tagName")) return error.NoSource;
            try capture.save(app.process.io, app.allocator, s.renderer, "reflection-source");
            _ = api.SendMessageW(s.window.hwnd, api.WM_SYSKEYDOWN, api.VK_MENU, 0x20380001);
        },
        2 => {
            try capture.save(app.process.io, app.allocator, s.renderer, "reflection-alt");
            if (!app.alt_preview_held or !s.focused or !visible(s, "\"zh\" | \"en\"")) return error.NoAltPreview;
            const cond = std.mem.find(u8, doc.text(), "@hasField(@TypeOf(locales), tag)") orelse return error.MissingCondition;
            const gold = try events.target(s, .{ .zig_detail = .{ .uid = doc.uid, .row = doc.rowAt(cond) } });
            try events.click(s, gold);
            if (app.overlay.mode != .language_info or std.mem.find(u8, app.overlay.info.notes(), "true") == null) return error.MissingConditionDetails;
            try events.key(s, api.VK_ESCAPE, .{});
            _ = api.SendMessageW(s.window.hwnd, api.WM_SYSKEYUP, api.VK_MENU, 0xc0380001);
        },
        3 => {
            if (app.alt_preview_held or !s.focused or !visible(s, "@tagName") or doc.revision != original or doc.caret.pos != at) return error.SourceNotRestored;
            const p = try events.target(s, .{ .zig_detail = .{ .uid = doc.uid, .row = doc.rowAt(at) } });
            try events.click(s, p);
        },
        4 => {
            if (app.overlay.mode != .language_info or std.mem.find(u8, app.overlay.info.notes(), "lang = .zh, id = .save   →   \"保存\"") == null) return error.MissingValueDetails;
            try capture.save(app.process.io, app.allocator, s.renderer, "reflection-detail");
            try events.key(s, api.VK_ESCAPE, .{});
            return app.command(.quit);
        },
        else => unreachable,
    }
    stage += 1;
    next = app.time() + 0.28;
    app.desk.startAnimation(app.time(), 0.45);
    app.desk.invalidate();
}
