//! Independent Win32/Vulkan consumer of the public UI package.
const std = @import("std");
const UI = @import("zide_ui");
const messages = @import("strings.zig").catalog;
const Win = @import("win");
const Vulkan = @import("vulkan");
const Renderer = @import("zide_renderer");
const Probe = @import("smoke.zig");
const types = @import("types.zig");
const ui = UI.controls;
const wide = std.unicode.utf8ToUtf16LeStringLiteral;
const clock = std.Io.Clock.awake;
const Action = types.Action;
pub const Desktop = Renderer.SimpleDesktop(Action);

const Gallery = struct {
    desk: Desktop = undefined,
    fields: @import("forms.zig"),
    sheet: *const UI.Appearance.Sheet,
    charts: @import("charts.zig") = .{},
    colors: @import("colors.zig") = .{},
    tools: @import("tools.zig"),
    settings: @import("settings.zig") = .{},
    nodes: @import("nodes.zig") = .{},
    toolbar: @import("toolbar.zig") = undefined,
    toasts: Desktop.Toasts = .{ .title = "Zide UI" },
    page: types.Page = .charts,
    render_style: UI.RenderStyle = .default,
    start: std.Io.Timestamp,
    origin: ui.Point = ui.none,
    grab: f32 = 0,
    last_click: ?Action = null,
    click_time: u64 = 0,
    probe: ?Probe = null,

    pub fn dialogs(self: *Gallery) Desktop.Dialogs {
        self.toasts.dismissAll();
        var host = self.desk.dialogs(self.desk.main.window);
        host.title = wide("Zide UI");
        if (self.probe) |*probe| host.observer = .{ .context = probe, .frame = Probe.dialog };
        return host;
    }

    pub fn notifyCaption(self: *Gallery, failed: bool, comptime caption: []const u8) void {
        const message = self.tools.history.pushLocalized(failed, messages.message(caption), .{});
        self.toasts.pushMessage(message);
        self.desk.main.request();
    }

    pub fn notify(self: *Gallery, failed: bool, text: []const u8) void {
        const message = self.tools.history.push(failed, "{s}", .{text});
        self.toasts.push(message, failed);
        self.desk.main.request();
    }

    pub fn activate(self: *Gallery, action: Action, now: f32) !void {
        const ms = Win.api.GetTickCount64();
        const double = ms -| self.click_time < Win.api.GetDoubleClickTime() and std.meta.eql(self.last_click, @as(?Action, action));
        self.click_time = if (double) 0 else ms;
        self.last_click = action;
        const fields = &self.fields;
        switch (action) {
            .page => |next| {
                _ = fields.form.dispatch(.focus_lost);
                _ = self.toolbar.form.dispatch(.focus_lost);
                self.toolbar.menu.close();
                self.settings.panel.searching = false;
                self.settings.recorder.cancel();
                self.colors.picker.cancel();
                if (next == .toolbar) self.toolbar.open(.window);
                self.desk.main.controls.keyboard = null;
                self.tools.terminal.setFocus(next == .terminal);
                self.tools.history_open = false;
                if (next == .browser and self.tools.local.source.roots.len == 0) try self.tools.load(self.desk.allocator, self.desk.io, self.tools.root);
                self.page = next;
                if (next == .charts) self.charts.since = now;
            },
            .theme => |theme| fields.form.control(fields.appearance).segments.selected = @intFromBool(theme == .light),
            .render_style => |style| self.render_style = style,
            .language => |next| {
                UI.i18n.setLanguage(next);
                _ = Win.api.SetWindowTextW(self.desk.main.window.hwnd, UI.i18n.wide(messages.message("Zide UI  ·  组件示例")).ptr);
                self.toasts.invalidate();
                self.desk.invalidate();
            },
            .variant => |variant| {
                self.charts.variant = variant;
                self.charts.since = now;
            },
            .setting => |target| self.settings.panel.activate(target),
            .shortcut => |op| switch (op) {
                .record => {
                    self.settings.panel.searching = false;
                    self.settings.recorder.begin();
                },
                .clear => self.settings.binding = .{},
                .reset => self.settings.binding = @import("settings.zig").default_chord,
            },
            .option => |option| {
                const value = self.settings.value(self, option);
                value.* = !value.*;
            },
            .picker => |part| {
                self.colors.activate(part);
                self.desk.main.controls.keyboard = action;
            },
            .reset_picker => self.colors.reset(),
            .preview => {
                _ = self.colors.group().toggle(action);
                self.desk.main.controls.keyboard = action;
            },
            .node => |i| self.nodes.selected = i,
            .canvas => self.nodes.selected = null,
            .reset_nodes => self.nodes.reset(),
            .chart => |i| self.charts.activate(i),
            .menu_title, .menu_option, .menu_search, .pad => try self.toolbar.activate(self, action, now),
            else => try self.tools.activate(self, action, double),
        }
    }

    fn draw(self: *Gallery, width: u32, height: u32, now: f32) !void {
        const before = clock.now(self.desk.io);
        const s = &self.desk.main;
        s.list.setAppearance(.{
            .theme = if (self.fields.form.control(self.fields.appearance).segments.selected == 0) .dark else .light,
            .render_style = self.render_style,
            .sheet = self.sheet,
        });
        const dt = std.math.clamp(now - s.last_frame, 0, 0.1);
        s.last_frame = now;
        const c = s.begin(width, height, now, false);
        try @import("view.zig").paint(self, c, dt);
        const ui_ns: u64 = @intCast(before.durationTo(clock.now(self.desk.io)).toNanoseconds());
        const serial = s.renderer.stats.frames;
        if (try s.renderer.draw(width, height, s.scale, now, c.tone(0x101116, 0xf5f7fb), s.list.commands.items)) return s.request();
        if (s.renderer.stats.frames == serial) return;
        const end: u64 = @intCast(self.start.durationTo(clock.now(self.desk.io)).toNanoseconds());
        self.tools.monitor.present(end, ui_ns, s.renderer, s.list.commands.items.len, width, height);
        if (self.probe) |*probe| try probe.frame(self);
    }

    fn handle(ctx: *anyopaque, window: *Win.Window, event: Win.Event) !Win.Action {
        const self: *Gallery = @ptrCast(@alignCast(ctx));
        if (self.probe != null and Probe.outsidePointer(event)) return .keep_open;
        const now = ui.f(self.start.durationTo(clock.now(self.desk.io)).toNanoseconds()) / 1_000_000_000;
        const s = &self.desk.main;
        switch (event) {
            .close_requested => return .close,
            .redraw => |size| try self.draw(size.width, size.height, now),
            .resized => |size| {
                s.visible = size.width > 0 and size.height > 0;
                if (!s.visible) self.tools.monitor.live.frames.breakInterval();
                s.request();
            },
            .timer => {
                if (self.probe != null and now > 45) return error.ExampleTimeout;
                if (Win.api.IsWindowEnabled(window.hwnd) == 0) return .keep_open;
                _ = self.tools.monitor.update(Win.api.GetTickCount64(), 1, &self.tools.usage);
                const changed = try self.tools.terminal.poll();
                self.toasts.sync(&self.desk, .{ .theme = s.list.theme, .render_style = s.list.render_style });
                const live = switch (self.page) {
                    .charts => now < self.charts.since + 0.8,
                    .forms => self.fields.form.control(self.fields.animate).toggle.checked,
                    .terminal => changed,
                    .performance, .nodes => true,
                    .settings => self.settings.bottom,
                    else => false,
                };
                if (self.probe != null or live or now < s.live_until) s.request();
            },
            else => {
                if (event == .focus_gained) s.focused = true;
                if (event == .focus_lost) s.focused = false;
                @import("input.zig").dispatch(self, window, event, now) catch |err| {
                    if (self.probe != null) return err;
                    self.notify(true, @errorName(err));
                };
                s.live_until = now + 0.72;
                s.request();
            },
        }
        return .keep_open;
    }
};

pub fn main(init: std.process.Init) !void {
    UI.i18n.setCatalog(&messages);
    var window = try Win.Window.init(UI.i18n.wide(messages.message("Zide UI  ·  组件示例")), 1172, 782);
    defer window.deinit();
    var gpu = try Vulkan.Context.init("UI component gallery", window.instance, window.hwnd);
    defer gpu.deinit();
    var diagnostic: UI.Style.Diagnostic = undefined;
    var sheet = UI.Style.compile(init.gpa, @embedFile("gallery.zss"), &diagnostic) catch |err| {
        if (err == error.InvalidStylesheet)
            std.debug.print("gallery.zss:{d}:{d} {s}\n", .{ diagnostic.line, diagnostic.column, diagnostic.message });
        return err;
    };
    defer sheet.deinit(init.gpa);
    var app = Gallery{
        .sheet = &sheet,
        .fields = try @import("forms.zig").init(init.gpa),
        .start = clock.now(init.io),
        .tools = undefined,
    };
    defer app.fields.form.deinit();
    app.toolbar = try @import("toolbar.zig").init(init.gpa);
    defer app.toolbar.deinit();
    defer app.settings.panel.deinit(init.gpa);
    const cwd = try std.process.currentPathAlloc(init.io, init.gpa);
    defer init.gpa.free(cwd);
    const root = init.environ_map.get("ZIDE_UI_GALLERY_ROOT") orelse ".";
    app.tools = .{ .root = try std.fs.path.resolveAlloc(init.gpa, &.{ cwd, root }) };
    defer app.tools.deinit(init.gpa);
    try app.desk.init(init, &window, &gpu);
    defer app.desk.deinit();
    defer app.toasts.deinit(init.gpa);
    app.tools.monitor.gpu_available = app.desk.primary.timer.pool != null;
    app.tools.monitor.gpu_name = std.mem.sliceTo(&gpu.device_name, 0);
    _ = app.tools.monitor.update(Win.api.GetTickCount64(), 1, &app.tools.usage);
    if (init.environ_map.get("ZIDE_UI_GALLERY_TEST") != null) {
        try std.Io.Dir.cwd().createDirPath(init.io, ".zig-cache/proofs");
        app.probe = .{};
    }
    try window.startTimer(1, 16);
    defer window.stopTimer(1);
    try window.run(&app, Gallery.handle);
    if (app.probe) |probe| if (!probe.passed) return error.ExampleIncomplete;
}
