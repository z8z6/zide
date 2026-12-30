const std = @import("std");
const Memory = @import("zide_ui").Memory;
const memory_policy = @import("memory.zig");
const messages = @import("../strings.zig").catalog;
const Win = @import("win");
const Vulkan = @import("vulkan");
const Renderer = @import("zide_renderer");
const Storage = @import("../storage/paths.zig");
const Preferences = @import("preferences/store.zig");
const CacheActions = @import("preferences/cache_actions.zig");
const Layers = @import("layers.zig");
const Layer = Layers.Layer;
const Browser = @import("files/browser.zig");
const Chrome = @import("chrome.zig");
const Paint = @import("paint.zig");
const ErrorNotice = @import("error_notice.zig");
const Panels = @import("layout/panels.zig");
const Graph = @import("visualization/panel.zig");
const Documents = @import("files/document_actions.zig");
const EditorOptions = @import("../editor/options.zig");
const WorkspaceActions = @import("files/workspace_actions.zig");
const Bookmarks = @import("../editor/bookmarks.zig");
const Terminal = @import("terminal_actions.zig");
const RemoteActions = @import("remote/actions.zig");
const RemoteEvents = @import("remote/events.zig");
const JumpPoint = @import("editor/jump_history.zig").Point;
const Language = @import("editor/language.zig");
const DebugPanel = @import("debug/panel.zig");
const ui = @import("interface.zig");
const Builds = @import("targets/actions.zig");
const Overlay = @import("overlay.zig");
const Toolbar = @import("commands/toolbar.zig");
const Sound = @import("sound.zig");
const Input = @import("input.zig");
const Action = ui.Action;
const Command = ui.Command;
const Window = Win.Window;
const Self = @This();
const Dock = ui.Dock;
const Item = Dock.Item;
const Desktop = Renderer.Desktop(Dock, Action);
pub const Surface = Desktop.Surface;
pub const Popup = Desktop.Popup;
const api = Win.api;
const style_timer = 1;
const animation_timer = 2;

allocator: std.mem.Allocator,
window: *Window,
desk: Desktop = undefined,
surface: *Surface = undefined,
process: std.process.Init,
layer: *Layer = undefined,
layers: Layers,
remotes: @import("../remote/registry.zig") = .{},
code_colors: @import("../editor/colors.zig") = .{},
editor_options: EditorOptions = .{},
language_settings: @import("../lsp/settings.zig") = .{},
formatters: @import("../format/settings.zig") = .{},
deck: @import("layout/deck.zig") = .{},
controls: *ui.Controls = undefined,
chrome: Chrome = .{},
monitor: @import("zide_ui").components.Performance = .{},
process_usage: Win.ProcessUsage = .{},
style_watch: Win.DirectoryWatch = .{},
playback: Win.PlaybackSpectrum = .{},
overlay: Overlay = .{},

sound: Sound,
theme: ui.Theme = .dark,
render_style: ui.RenderStyle = .default,
light_mode: ui.LightMode = ui.default_light_mode,
menu_search: ui.MenuSearch = .auto,
keymap: @import("commands/keymap.zig") = .{},
put_text: Win.desktop.TextWriter = Win.desktop.putText,
typography: ui.Typography = .{},
toasts: Desktop.Toasts = .{
    .title = "Zide",
},
scale: f32 = 1,
depth: usize = 0,
start_time: std.Io.Timestamp,
click_owner: ?Dock.Id = null,
suppress_space: bool = false,
recorded_key: ?u16 = null,
shift_tap: @import("commands/shift_tap.zig") = .{},
alt_preview_held: bool = false,
click_time: f32 = -5,
click_point: ui.Point = ui.none,
click_count: usize = 0,
link_press: ?struct { uid: u64, revision: u64, offset: usize } = null,
drag_offset: f32 = 0,
dragged: bool = false,
status_drop: ?ui.Status.Edge = null,
drag_origin: ui.Point = ui.none,
drag_word: ?@import("../editor/document.zig").Range = null,
last_title: ?usize = null,
last_dirty: bool = false,

pub fn run(host: std.process.Init, window: *Window, device: *const Vulkan.Context) !void {
    var manager: Memory = undefined;
    manager.init(host.gpa, memory_policy.limits);
    const gpu = memory_policy.device(device, &manager);
    try runManaged(host, window, &gpu, &manager);
    // All workers have joined and renderers have released device allocations.
    if (@hasDecl(@import("root"), "exercise") or @import("builtin").mode == .debug)
        try manager.checkEmpty();
}

fn runManaged(host: std.process.Init, window: *Window, gpu: *const Vulkan.Context, manager: *Memory) !void {
    ui.i18n.setCatalog(messages);
    const permanent = manager.allocator(.permanent);
    const a = manager.allocator(.workspace);
    const temp = Memory.bindTemporary(a);
    defer temp.end();
    var startup = std.heap.ArenaAllocator.init(permanent);
    defer startup.deinit();
    var process = host;
    process.gpa = a;
    process.arena = &startup;

    var storage = try Storage.init(process);
    defer storage.deinit(a);
    const app = try permanent.create(Self);
    defer permanent.destroy(app);
    app.* = .{
        .layers = .{ .storage = &storage },
        .allocator = a,
        .window = window,
        .process = process,
        .sound = .{ .allocator = permanent },
        .monitor = .{ .memory_source = manager },
        .start_time = std.Io.Clock.awake.now(process.io),
    };
    try app.desk.init(process, window, gpu);
    defer app.desk.deinit();
    defer app.toasts.deinit(a);
    defer app.overlay.toolbar.deinit(a);
    defer app.overlay.browser_path.deinit(a);
    defer app.overlay.format_prompt.field.deinit(a);
    app.bind(&app.desk.main);
    app.desk.primary.timer = Vulkan.Timestamps.init(gpu);
    app.monitor.gpu_available = app.desk.primary.timer.pool != null;
    app.monitor.gpu_name = std.mem.sliceTo(&gpu.device_name, 0);
    app.chrome.monitor = &app.monitor;
    _ = app.monitor.update(api.GetTickCount64(), 1, &app.process_usage);
    // Window probes supply their own deterministic bands. Only the editor
    // subscribes to the default playback endpoint.
    if (!@hasDecl(@import("root"), "exercise")) app.playback.start();
    defer app.playback.deinit();
    defer app.sound.deinit();
    defer app.remotes.deinit(a);
    defer app.language_settings.deinit(a);
    defer app.formatters.deinit(a);
    defer app.layers.deinit();
    app.layer = try app.layers.add(process, .startup);
    app.overlay.registry = &app.remotes;
    if (storage.dir(.config)) |config| {
        if (@import("../lsp/settings.zig").read(a, process.io, config)) |loaded| {
            if (loaded) |settings| app.language_settings = settings;
        } else |err| app.report(err);
        if (@import("../format/settings.zig").read(a, process.io, config)) |loaded| {
            if (loaded) |settings| app.formatters = settings;
        } else |err| app.report(err);
        app.remotes.reload(process, config, storage.legacyFor(storage.location.root)) catch |err| app.report(err);
    } else if (storage.problem) |err| {
        if (err == error.ChooseDataPath)
            app.tell(true, "程序位于 C 盘，请先选择数据目录或确认使用默认位置", .{})
        else
            app.tell(true, "数据目录不可用，请重新选择位置", .{});
    } else app.report(error.MissingStateDirectory);
    window.ui_zoom = app.typography.zoom();
    const issue = app.layer.ws.initial_issue;
    app.layer.session.restore(app) catch |err| app.report(err);
    if (issue) |err| app.report(err);
    for (app.layers.items()) |layer| layer.ws.matching.ignore_case = app.editor_options.ignore_case;
    app.applyIndentation();
    if (storage.problem != null) app.selectItem(.cache);
    // Every layer uses the same stylesheet path. A single handle covers them
    // all, and a layer switch still reads immediately even without a signal.
    app.style_watch = Win.DirectoryWatch.init(a, std.fs.path.dirname(app.layer.styles.path) orelse ".");
    defer app.style_watch.deinit();
    try app.reload();
    try window.startTimer(style_timer, 300);
    defer window.stopTimer(style_timer);
    try window.startTimer(animation_timer, 10);
    defer window.stopTimer(animation_timer);
    try window.runWithIdle(app, onEvent, onIdle);
    app.rememberWorkspace();
}

fn rememberWorkspace(self: *Self) void {
    @import("../editor/last_workspace.zig").remember(&self.layer.ws, self.layers.storage.dir(.config)) catch |err| {
        std.log.warn("Could not remember the last workspace: {s}", .{@errorName(err)});
    };
}

/// Global UI setting. Invalidate both live windows and cached layer previews.
pub fn setLanguage(self: *Self, value: ui.i18n.Language) void {
    if (ui.i18n.language() == value) return;
    ui.i18n.setLanguage(value);
    self.invalidateAppearance();
}

pub fn setTheme(self: *Self, value: ui.Theme) void {
    if (self.theme == value) return;
    self.theme = value;
    self.invalidateAppearance();
}

pub fn setRenderStyle(self: *Self, value: ui.RenderStyle) void {
    if (self.render_style == value) return;
    self.render_style = value;
    self.invalidateAppearance();
}

pub fn setLightMode(self: *Self, value: ui.LightMode) void {
    if (self.light_mode == value) return;
    self.light_mode = value;
    self.invalidateAppearance();
}

fn invalidateAppearance(self: *Self) void {
    for (self.layers.items()) |layer| layer.preview_theme = null;
    self.desk.invalidate();
    self.toasts.invalidate();
}

/// Local to a single action. Retained results belong to a layer or document.
pub fn scratchArena(self: *const Self) std.heap.ArenaAllocator {
    return .init(Memory.select(self.allocator, .scratch));
}

pub fn time(self: *Self) f32 {
    return ui.f(self.start_time.durationTo(std.Io.Clock.awake.now(self.layer.ws.io)).toNanoseconds()) / 1_000_000_000;
}
pub fn cue(self: *Self, s: Sound.Cue) void {
    self.sound.play(s, api.GetTickCount64());
}
pub fn dialogs(self: *Self) Desktop.Dialogs {
    self.toasts.dismissAll();
    var host = self.desk.dialogs(self.window);
    host.toasts = &self.toasts;
    host.history = &self.overlay.notifications;
    host.toast_options = self.toastOptions();
    host.appearance = Paint.appearance(self, self.layer);
    host.reduced = self.layer.view.reduced;
    host.title = std.unicode.utf8ToUtf16LeStringLiteral("Zide");
    if (@hasDecl(@import("root"), "dialogFrame")) host.observer = .{
        .context = self,
        .frame = struct {
            fn frame(context: *anyopaque, popup: *Popup) anyerror!void {
                try @import("root").dialogFrame(@ptrCast(@alignCast(context)), popup);
            }
        }.frame,
    };
    return host;
}

fn toastOptions(self: *Self) Desktop.Toasts.Options {
    self.toasts.window_title = ui.i18n.wide(messages.message(.zide_notifications));
    return .{
        .put_text = self.put_text,
        .theme = self.theme,
        .render_style = self.render_style,
        .light_mode = self.light_mode,
        .reduced = self.layer.view.reduced,
        .bottom_inset = self.layer.frame.bounds(.bottom).height,
        .dialog = Paint.appearance(self, self.layer).style(.dialog),
    };
}

pub fn syncToasts(self: *Self) void {
    self.toasts.sync(&self.desk, self.toastOptions());
}

pub fn tell(self: *Self, fail: bool, comptime fmt: []const u8, args: anytype) void {
    self.presentNotice(self.overlay.notifications.pushLocalized(fail, messages.messageOrSource(fmt), args));
}

pub fn tellText(self: *Self, fail: bool, value: ui.i18n.Message) void {
    self.presentNotice(self.overlay.notifications.pushText(fail, value));
}

pub fn noticeSink(self: *Self) @import("zide_ui").components.Notifications.Sink {
    return .{ .context = self, .deliver = struct {
        fn deliver(context: *anyopaque, fail: bool, value: ui.i18n.Message) void {
            const app: *Self = @ptrCast(@alignCast(context));
            app.tellText(fail, value);
        }
    }.deliver };
}

fn presentNotice(self: *Self, message: *const @import("zide_ui").components.Notifications.Message) void {
    if (self.overlay.mode != .notifications) self.toasts.pushMessage(message);
    self.desk.main.request();
}
/// Background services report to notification history. Their activity must
/// never alter the last build, test or run transcript.
pub fn backgroundError(self: *Self, layer: *const Layer, err: anyerror) void {
    self.tell(true, "{s}  ·  {s}", .{ layer.name(), @errorName(err) });
}
fn report(self: *Self, err: anyerror) void {
    self.presentNotice(ErrorNotice.push(&self.overlay.notifications, err));
}

fn layerError(self: *Self, layer: *const Layer, err: anyerror) void {
    if (layer == self.layer or err == error.UnsupportedFileFormat) self.report(err) else self.backgroundError(layer, err);
}

fn reload(self: *Self) !void {
    self.layer.style_error = switch (try self.layer.styles.poll(&self.layer.frame.ui, &self.layer.frame.targets)) {
        .unchanged => return,
        .applied => null,
        .invalid => |issue| std.fmt.bufPrint(&self.layer.style_buf, "ZSS   {d}:{d}   {s}", .{ issue.line, issue.column, issue.message }) catch "Invalid ZSS",
        .unreadable => |err| std.fmt.bufPrint(&self.layer.style_buf, "ZSS   {s}", .{@errorName(err)}) catch "Cannot read ZSS",
    };
    if (self.layer.style_error) |message| self.tell(true, "{s}", .{message});
    self.desk.invalidate();
}
// Win32 can synchronously deliver another event during capture, focus or
// window activation. Restore the caller's viewport when that event returns.
fn bind(self: *Self, s: *Surface) void {
    self.surface = s;
    self.window = s.window;
    self.controls = &s.controls;
    self.scale = s.scale;
}
fn onEvent(ptr: *anyopaque, window: *Window, event: Win.Event) !Win.Action {
    const self: *Self = @ptrCast(@alignCast(ptr));
    const s = self.desk.lookup(window) orelse return .keep_open;
    const previous = self.surface;
    self.depth += 1;
    defer {
        if (self.status_drop != null or !self.layer.host.dragging()) self.desk.preview.hide();
        self.depth -= 1;
        self.bind(previous);
    }
    self.bind(s);
    const now = self.time();
    switch (event) {
        .redraw => |size| {
            window.ime.setTarget(window.hwnd, Input.imeTarget(self));
            const root = @import("root");
            const audit = Memory.audit(self.allocator, .draw, s.renderer.stats.frames >= 60 and s.renderer.presenter.swapchain.extent.width == size.width and s.renderer.presenter.swapchain.extent.height == size.height);
            defer audit.end();
            if (@hasDecl(root, "measurePaint")) root.measurePaint(true);
            defer if (@hasDecl(root, "measurePaint")) root.measurePaint(false);
            try Paint.redraw(self, size.width, size.height, now);
        },
        .resized => |size| {
            self.layer.language.dismissHover(s.group);
            s.visible = size.width != 0 and size.height != 0;
            if (!s.visible and s.group == null) self.monitor.live.frames.breakInterval();
            if (s.visible) {
                if (self.owns(.doc(self.layer.ws.active))) self.layer.ws.doc().reveal = true;
                s.request();
            }
        },
        .timer => |id| if (self.depth == 1 and s.group == null) {
            switch (id) {
                style_timer => if (self.layer.styles.due(&self.style_watch)) try self.reload(),
                animation_timer => try self.tick(now),
                else => {},
            }
        },
        .close_requested => {
            if (s.group) |id| {
                self.rejoin(id);
            } else {
                const close = Documents.confirmAll(self) catch |err| {
                    self.report(err);
                    return .keep_open;
                };
                if (close) return .close;
            }
        },
        .focus_gained => {
            s.focused = true;
            self.layer.invalidateGit();
            self.layer.view.last_move = now;
            if (s.group) |id| {
                const group = &self.layer.frame.dock.nodes[id];
                if (group.kind == .tabs and group.floating != null) {
                    if (group.tabs().current.document()) |i| self.activate(i);
                }
            }
            self.desk.invalidate();
        },
        .focus_lost => {
            self.layer.language.dismissHover(s.group);
            self.link_press = null;
            s.focused = false;
            self.alt_preview_held = false;
            self.layer.git.closeMenu();
            if (self.owns(.settings)) self.layer.settings.selector.close();
            self.suppress_space = false;
            self.recorded_key = null;
            self.shift_tap.cancel();
            if (Action.same(.font_size, s.controls.pressed)) self.layer.settings.cancelFont(&self.layer.view);
            if (s.controls.pressed != null) self.layer.host.cancel();
            if (self.owns(.code_colors)) self.layer.colors_panel.cancel(self);
            s.controls.pressed = null;
            self.status_drop = null;
            s.controls.keyboard = null;
            s.controls.update(ui.none, now);
            window.releasePointer();
            if (self.overlay.owner == s.group) self.overlay.close();
            self.clearFilters();
            self.desk.invalidate();
        },
        else => {
            if (event == .mouse_button and event.mouse_button.pressed) window.ime.cancel(window.hwnd);
            Input.handle(self, event) catch |err| self.report(err);
            if (event == .mouse_move and s.controls.pressed == null or event == .pointer_left) {
                s.live_until = now + 0.23;
                s.request();
            } else {
                self.desk.startAnimation(now, 0.39);
                self.desk.invalidate();
            }
        },
    }
    return .keep_open;
}
// The foreground frame rate is driven by completed renders, not WM_TIMER.
// Never self-invalidate in WM_PAINT: it can starve the timers for jobs, style
// reloads and switching workspaces.
fn onIdle(ptr: *anyopaque) void {
    const self: *Self = @ptrCast(@alignCast(ptr));
    const now = self.time();
    self.animate(&self.desk.main, now);
    for (self.desk.tools) |tool| if (tool) |t| self.animate(&t.surface, now);
}

fn tick(self: *Self, now: f32) !void {
    if (self.deck.pending != null and self.desk.primary.capture_slot == null) try self.switchLayer(now);
    if (!self.deck.open and self.deck.pending == null and self.layer.views.pending != null) self.switchView(now) catch |err| self.report(err);
    if (self.deck.open and Paint.stalePreview(self) != null) self.desk.main.request();
    if (self.deck.open) self.desk.closeTools() else self.desk.sync(&self.layer.frame.dock, self, onEvent) catch |err| self.report(err);
    const old_tree = self.layer.ws.tree_version;
    // File and symbol queries never include remote profiles. Don't launch
    // discovery for them or rerank a large file list when discovery finishes.
    const Search = @import("search/query.zig");
    const palette_profiles = self.overlay.mode == .search and Search.usesProfiles(self.overlay.scope, self.overlay.value());
    const search_panel = &self.layer.search_panel;
    const panel_profiles = Search.usesProfiles(search_panel.scope, search_panel.box.value());
    const discover = self.layer.frame.dock.isActive(.remote) or palette_profiles or (panel_profiles and self.layer.frame.dock.isActive(.search_panel));
    const profiles_changed = self.remotes.pollWsl(self.allocator, self.process.io, discover) catch false;
    if (profiles_changed and panel_profiles) search_panel.refresh_pending = true;
    if (profiles_changed) self.desk.invalidate();
    if (self.layer.visuals.classes.poll() or self.layer.visuals.memory.poll(now)) self.desk.invalidate();
    if (self.layer.frame.dock.isActive(.graph) and self.layer.visuals.markdown.poll(now)) self.desk.invalidate();
    if (self.layer.frame.dock.isActive(.browser) and self.layer.thumbnails.poll(now)) self.desk.invalidate();
    const indexed = try self.layer.ws.indexNext();
    if (indexed or (profiles_changed and palette_profiles)) {
        const replaced = old_tree != self.layer.ws.tree_version;
        if (replaced) self.layer.resetBrowsers();
        if (self.overlay.mode == .search or (replaced and self.overlay.mode == .quick)) {
            const choice = self.overlay.current();
            self.overlay.filter(&self.layer.ws);
            if (choice) |old| for (self.overlay.results[0..self.overlay.count], 0..) |a, i| {
                if (old.same(a)) {
                    self.overlay.selected = i;
                    break;
                }
            };
        }
        if (replaced or (indexed and !self.layer.ws.files.indexing())) self.layer.search_panel.refresh_pending = true;
        if (replaced or self.layer.frame.dock.isActive(.browser) or self.overlay.mode == .search) self.desk.invalidate();
    }
    if (!self.deck.open and self.layer.frame.dock.isActive(.search_panel)) {
        const panel = &self.layer.search_panel;
        if (!panel.initialized or panel.refresh_pending) {
            try panel.update(self);
            self.desk.invalidate();
        }
    }
    var windows: usize = 1;
    for (self.desk.tools) |tool| if (tool != null) {
        windows += 1;
    };
    const now_ms = api.GetTickCount64();
    if (self.playback.started() and self.monitor.spectrum.update(now_ms, self.layer.view.reduced, self.playback.read()) and
        self.desk.main.visible and self.chrome.roll.progress < 1) self.desk.main.request();
    if (self.monitor.update(now_ms, windows, &self.process_usage)) {
        const second = self.chrome.updateClock();
        if (self.layer.frame.dock.isActive(.performance)) self.desk.invalidate() else if (self.desk.main.focused or (second and self.chrome.roll.progress < 1)) self.desk.main.request();
    }
    for (self.layers.items()) |layer| {
        DebugPanel.poll(self, layer) catch |err| self.layerError(layer, err);
        const git_visible = layer == self.layer and !self.deck.open and layer.frame.dock.isActive(.git);
        layer.git.notifier = self.noticeSink();
        const directory = layer.gitDirectory();
        const old_status = layer.git.status();
        const git_changed = layer.git.poll(self.allocator, self.process.io, self.process.environ_map, directory, git_visible) catch |err| blk: {
            if (git_visible) self.report(err) else self.backgroundError(layer, err);
            break :blk false;
        };
        if (git_changed and git_visible) self.desk.invalidate();
        layer.git_ui.update(self, layer, old_status != layer.git.status(), api.GetTickCount64()) catch |err| self.layerError(layer, err);
        const git_ready = layer == self.layer and !self.deck.open and layer.ws.remote() == null and !layer.git.mutating();
        if (git_ready) {
            const git_now = api.GetTickCount64();
            for (layer.ws.tabs.items, 0..) |*doc, i| {
                if (!layer.frame.dock.isActive(.doc(i))) continue;
                if (doc.git_lines.poll(self.process.io, self.process.environ_map, doc, git_now) catch false) self.desk.invalidate();
            }
        }
        const show_blame = self.editor_options.line_blame and git_ready;
        if (layer.blame.poll(self.process.io, self.process.environ_map, if (show_blame) layer.ws.doc() else null, api.GetTickCount64()) catch false)
            self.desk.invalidate();
        self.configureIndent(layer.ws.doc());
        const analyzed = layer.ws.pollAnalysis(now_ms) catch |err| blk: {
            self.layerError(layer, err);
            break :blk false;
        };
        if (analyzed and layer == self.layer) self.desk.invalidate();
        Language.poll(self, layer, api.GetTickCount64()) catch |err| self.layerError(layer, err);
        layer.formatting.poll(self, layer, api.GetTickCount64()) catch |err| self.layerError(layer, err);
        RemoteEvents.poll(self, layer, api.GetTickCount64()) catch |err| self.layerError(layer, err);
        if (layer.ws.bookmarks.issue) |err| {
            self.layerError(layer, err);
            layer.ws.bookmarks.issue = null;
        }
        layer.session.saveBookmarks(&layer.ws, api.GetTickCount64()) catch |err| self.layerError(layer, err);
        const visible = layer == self.layer and !self.deck.open and layer.frame.dock.isActive(.cache);
        const roots = if (layer.ws.remote() == null) layer.ws.folders.paths else &.{};
        if (layer.cache.usage.update(self.allocator, self.process.io, self.layers.storage, roots, visible)) {
            if (layer.cache.usage.failed) self.tell(true, "统计失败，请刷新重试", .{});
            self.desk.invalidate();
        }
        const changed = try layer.terminal.poll();
        if (changed and layer == self.layer and layer.frame.dock.isActive(.terminal)) self.desk.invalidate();
    }
    Documents.autoSave(self, api.GetTickCount64());
    for (self.layers.items()) |layer| Builds.tick(self, layer) catch |err| self.layerError(layer, err);
    self.syncToasts();
    if (@hasDecl(@import("root"), "exercise")) try @import("root").exercise(self);
}
fn animate(self: *Self, s: *Surface, now: f32) void {
    if (!s.visible) return;
    const ctl = &s.controls;
    const idle = now - s.last_frame;
    const tip = ctl.hover != null and now - ctl.hover_at >= 0.65 and s.last_frame - ctl.hover_at < 0.65;
    const live = !self.layer.view.reduced and (s.focused or s.live_until > now);
    if (live or tip or (s.group == null and self.chrome.roll.moving()) or (self.layer.tasksRunning() and idle >= 0.10)) s.request();
}
pub fn preferenceFocus(self: *Self) ?Item {
    const dock = &self.layer.frame.dock;
    if (dock.selected >= dock.nodes.len) return null;
    const node = &dock.nodes[dock.selected];
    if (node.kind != .tabs) return null;
    const it = node.kind.tabs.current;
    return switch (it) {
        .settings, .code_colors, .language_paths => if (dock.isActive(it) and self.owns(it)) it else null,
        else => null,
    };
}
pub fn settingsFocused(self: *Self) bool {
    return self.preferenceFocus() == .settings;
}
pub fn preferenceScroll(self: *Self, area: @import("preferences/language_nav.zig").Area) *@import("preferences/language_nav.zig").Scroll {
    return switch (area) {
        .roles => &self.layer.colors_panel.roles_scroll,
        .picker => &self.layer.colors_panel.picker_scroll,
        .paths => &self.layer.language_panel.scroll,
        .color_list => &self.layer.colors_panel.nav.scroll,
        .language_list => &self.layer.language_panel.nav.scroll,
    };
}
pub fn gitFocused(self: *Self) bool {
    return self.layer.git.hasFocus() and self.owns(.git) and self.layer.frame.dock.isActive(.git);
}

pub fn searchFocused(self: *Self) bool {
    return self.layer.search_panel.focused and self.owns(.search_panel) and self.layer.frame.dock.isActive(.search_panel);
}

pub fn buildFocused(self: *Self) ?*@import("targets/build.zig") {
    const l = self.layer;
    if (!l.targets.configuring and l.targets.browser.focused and l.frame.dock.isActive(.targets) and self.owns(.targets)) return &l.targets.browser;
    return null;
}
pub fn launchFocused(self: *Self) ?*@import("targets/launch.zig") {
    const l = self.layer;
    if (l.targets.configuring and l.targets.editor.focused and l.frame.dock.isActive(.targets) and self.owns(.targets)) return &l.targets.editor;
    return null;
}
pub fn clearFilters(self: *Self) void {
    self.layer.targets.focus(false);
    self.layer.search_panel.focused = false;
    self.layer.git.blur();
    self.layer.colors_panel.cancel(self);
    self.layer.settings.recorder.cancel();
    self.layer.settings.panel.searching = false;
    self.layer.browser.filtering = false;
    self.layer.browser.focused = false;
    self.layer.inspector.filtering = false;
}
fn configureIndent(self: *Self, doc: *@import("../editor/document.zig")) void {
    const config = self.formatters.get(@import("../languages/registry.zig").Language.detect(doc.path));
    doc.setIndent(config.indent, config.spaces);
}

pub fn applyIndentation(self: *Self) void {
    for (self.layers.items()) |layer| {
        for (layer.ws.tabs.items) |*doc| self.configureIndent(doc);
        layer.language.manager.clearHints(&layer.ws);
        layer.preview_theme = null;
    }
    self.desk.invalidate();
}

pub fn changedTab(self: *Self) void {
    self.layer.views.active().jumps.pending = null;
    self.configureIndent(self.layer.ws.doc());
    self.layer.language.cancel();
    self.last_title = null;
    self.overlay.close();
    self.layer.inspector.symbol_first = 0;
    self.layer.inspector.details_first = 0;
    self.controls.keyboard = null;
    self.clearFilters();
    self.layer.view.last_move = self.time();
    self.layer.view.caret.valid = false;
}
pub fn owns(self: *Self, it: Item) bool {
    const m = &self.layer.frame.dock;
    const id = m.find(it) orelse return false;
    return if (self.surface.group) |owner| owner == id and m.nodes[id].floating != null else m.nodes[id].floating == null;
}
pub fn itemAt(self: *Self, p: ui.Point) ?Item {
    const d = &self.layer.frame.dock;
    const id = self.surface.group orelse d.at(p, null) orelse return null;
    const n = &d.nodes[id];
    if (n.kind != .tabs or !n.bounds.contains(p)) return null;
    return n.tabs().current;
}
pub fn activate(self: *Self, index: usize) void {
    if (index >= self.layer.ws.tabs.items.len) return;
    if (self.layer.ws.active != index) {
        self.layer.ws.activate(index);
        self.changedTab();
    }
    _ = self.layer.frame.dock.select(.doc(index));
}
fn newDraft(self: *Self, comptime language: @import("../languages/registry.zig").Language) !void {
    try self.layer.newDraft(language);
    self.focusOpenedDocument();
}
fn focusOpenedDocument(self: *Self) void {
    self.changedTab();
    self.selectItem(.doc(self.layer.ws.active));
}
pub fn openFile(self: *Self, path: []const u8) !void {
    try self.openFileAt(path, .start);
}
pub fn openFileAt(self: *Self, path: []const u8, location: @import("../workspace/remote.zig").Location) !void {
    const from = if (location == .start or location == .replay) null else JumpPoint.capture(self.layer.ws.doc());
    if (!try self.layer.openDocument(path, location)) {
        self.layer.views.active().jumps.pending = if (location == .replay) location.replay.ticket else null;
        self.layer.terminal.setFocus(false);
        self.desk.invalidate();
        return;
    }
    self.focusOpenedDocument();
    try RemoteEvents.locate(self.layer, location, from);
}

pub fn jumpToSymbol(self: *Self, existing: ?usize, path: []const u8, symbol: @import("../editor/catalog.zig").Symbol) !void {
    const ws = &self.layer.ws;
    if (existing == null and ws.remote() != null)
        return self.openFileAt(path, .{ .match = .{ .row = symbol.row, .col = 0 } });
    const from = JumpPoint.capture(ws.doc());
    if (existing) |index| self.selectItem(.doc(index)) else try self.openFile(path);
    try @import("search/query.zig").position(ws, symbol);
    try self.layer.rememberJump(from);
}

pub fn replayJump(self: *Self, forward: bool) !void {
    const layer = self.layer;
    const history = &layer.views.active().jumps;
    const ws = &layer.ws;
    history.pending = null;
    while (history.target(forward)) |point| : (history.advance(forward)) {
        if (point.isCurrent(ws.doc())) continue;
        if (ws.findUid(point.uid)) |index| {
            self.clearFilters();
            self.selectItem(.doc(index));
            layer.restoreJump(forward);
            self.desk.invalidate();
            return;
        }
        // A closed scratch buffer has no path. Reopen saved files through
        // the layer's backend, including SSH, without recording a new jump.
        const path = point.path orelse continue;
        layer.jump_serial +%= 1;
        self.openFileAt(path, .{ .replay = .{ .ticket = layer.jump_serial, .forward = forward } }) catch |err| {
            if (@import("editor/jump_history.zig").unavailable(err)) continue;
            return err;
        };
        return;
    }
}
pub fn selectItem(self: *Self, it: Item) void {
    if (it != .graph) self.layer.visuals.binary.focused = false;
    if (it != .git) self.layer.git.blur();
    if (it == .search_panel) {
        self.clearFilters();
        self.controls.keyboard = null;
    }
    self.layer.search_panel.focused = it == .search_panel;
    if (it == .targets) {
        self.clearFilters();
        self.controls.keyboard = null;
        Builds.ensure(self.layer) catch |err| self.report(err);
    }
    self.layer.targets.focus(it == .targets);
    if (it == .settings or it == .code_colors or it == .language_paths) self.clearFilters() else {
        self.layer.settings.panel.searching = false;
        self.layer.colors_panel.cancel(self);
    }
    const terminal = &self.layer.terminal;
    if (it == .terminal) {
        self.clearFilters();
        if (!terminal.hasSession()) {
            Terminal.activate(self, .{ .open = .powershell }) catch |err| self.report(err);
            return;
        }
        terminal.setFocus(true);
        self.controls.keyboard = null;
    } else terminal.setFocus(false);
    if (it.document()) |d| self.activate(d);
    const id = self.layer.frame.dock.select(it);
    if (id == Dock.invalid) return;
    const target = if (self.layer.frame.dock.nodes[id].floating != null) self.desk.group(id) orelse return else &self.desk.main;
    if (target != self.surface) target.window.activate();
}
fn closeItem(self: *Self, it: Item) !void {
    try self.closeItems(&.{it}, null);
}
fn closeGroup(self: *Self, id: Dock.Id) !void {
    const m = &self.layer.frame.dock;
    if (id >= Dock.max_nodes or m.nodes[id].kind != .tabs or m.visibleCount(id) == 0) return;
    // Closing a document can prune this node and renumber the remaining tabs.
    const snapshot = m.nodes[id].kind.tabs;
    try self.closeItems(snapshot.slice(), id);
}
fn closeUnpinned(self: *Self) !void {
    var items: [Panels.max_documents]Item = undefined;
    var count: usize = 0;
    for (self.layer.ws.tabs.items, 0..) |*tab, i| {
        if (tab.pinned or tab.start_page) continue;
        items[count] = .doc(i);
        count += 1;
    }
    if (count != 0) try self.closeItems(items[0..count], null);
}

fn closeItems(self: *Self, items: []const Item, group: ?Dock.Id) !void {
    const ws = &self.layer.ws;
    const m = &self.layer.frame.dock;
    // Ask in display order before mutating any view. Cancel, a failed save or
    // an outstanding remote write leaves the entire group in place.
    var closing: [Panels.max_documents]bool = @splat(false);
    var count: usize = 0;
    for (items) |it| {
        const i = it.document() orelse continue;
        if (i < ws.tabs.items.len and ws.tabs.items[i].start_page) continue;
        if (i >= ws.tabs.items.len or !try Documents.confirmClose(self, self.layer, i)) return;
        closing[i] = true;
        count += 1;
    }

    const restore = if (group) |id| m.selected == id else self.preferenceFocus() == items[0];
    const last = count == ws.tabs.items.len;
    defer self.layoutChanged();
    if (count != 0) {
        // Descending indices stay valid in the workspace and all hidden views.
        var i = ws.tabs.items.len;
        while (i > 0) {
            i -= 1;
            if (closing[i]) try self.layer.closeDocument(i);
        }
        self.changedTab();
    }
    for (items) |it| {
        if (it.document() != null) continue;
        if (it == .terminal) self.layer.terminal.setFocus(false);
        if (it == .git) self.layer.git.blur();
        if (it == .search_panel) self.layer.search_panel.focused = false;
        if (it == .targets) self.layer.targets.focus(false);
        m.hide(it);
    }
    if (last) {
        // A click that closed the last tab must not count towards a double-click.
        self.click_count = 0;
        self.click_time = -5;
        if (group) |id| {
            if (m.nodes[id].floating != null) _ = m.redock(id);
        }
        self.selectItem(.doc(ws.active));
    }
    if (restore and !last) self.selectItem(.doc(ws.active));
}
pub fn layoutChanged(self: *Self) void {
    self.status_drop = null;
    self.layer.host.cancel();
    self.layer.host.slots = @splat(null);
    self.overlay.close();
    self.clearFilters();
    self.layer.ws.doc().reveal = true;
    self.desk.invalidate();
}
fn rejoin(self: *Self, id: Dock.Id) void {
    const m = &self.layer.frame.dock;
    if (m.redock(id)) {
        if (m.nodes[m.selected].tabs().current.document()) |i| self.activate(i);
        self.layoutChanged();
        self.cue(.slide);
    }
}
pub fn zoom(self: *Self, id: Dock.Id) void {
    if (id >= Dock.max_nodes) return;
    if (self.layer.frame.dock.nodes[id].floating != null) {
        if (self.desk.group(id)) |s| s.window.toggleMaximize();
    } else self.layer.frame.dock.toggleZoom(id);
    self.layer.ws.doc().reveal = true;
}
pub fn dockMenu(self: *Self, id: Dock.Id, p: ui.Point) void {
    self.openOverlay(.dock, p);
    self.overlay.target = id;
    const n = &self.layer.frame.dock.nodes[id];
    const item = n.kind.tabs.current;
    if (item.document() == null) self.overlay.pin_target = item;
    const tab = if (item.document()) |index| &self.layer.ws.tabs.items[index] else null;
    const kind: Toolbar.DockKind = if (tab) |d|
        if (d.start_page) .start_page else if (d.untitled) .draft else .document
    else
        .tool;
    Toolbar.dockMenu(&self.overlay.toolbar, n.floating != null, kind, if (tab) |d| d.pinned else false);
}
pub fn browserMenu(self: *Self, action: ui.Action, p: ui.Point) !void {
    const ws = &self.layer.ws;
    const path = Browser.contextPath(ws, action) orelse return;
    self.openOverlay(.dock, p);
    try self.overlay.browser_path.appendSlice(self.allocator, path);
    const file = if (ws.findEntry(path)) |i| !ws.entries()[i].folder else false;
    Toolbar.browserMenu(&self.overlay.toolbar, file);
}
pub fn statusMenu(self: *Self, item: Item, p: ui.Point) void {
    self.openOverlay(.dock, p);
    self.overlay.pin_target = item;
    Toolbar.statusMenu(&self.overlay.toolbar);
}
pub fn openOverlay(self: *Self, mode: Overlay.Mode, at: ui.Point) void {
    self.controls.keyboard = null;
    self.clearFilters();
    self.overlay.owner = self.surface.group;
    self.overlay.target = self.surface.group orelse self.layer.frame.dock.selected;
    if (mode == .find) {
        self.selectItem(.doc(self.layer.ws.active));
        const id = self.layer.frame.dock.find(.doc(self.layer.ws.active)).?;
        self.overlay.owner = if (self.layer.frame.dock.nodes[id].floating != null) id else null;
    }
    self.overlay.show(mode, at, self.time(), &self.layer.ws);
    if (self.menu_search != .auto and Toolbar.titleCommand(mode) != null) {
        self.overlay.toolbar.showSearch(self.menu_search == .on);
    }
}
fn menu(self: *Self, mode: Overlay.Mode, cmd: Command) void {
    var p = self.controls.pointer;
    for (self.controls.hits.items) |hit| {
        if (Action.cmd(cmd).same(hit.action)) {
            p = .{ .x = hit.bounds.x, .y = ui.bottom(hit.bounds) + 6 };
            if (mode == .more) p.x = ui.right(hit.bounds) - 266;
            break;
        }
    }
    self.openOverlay(mode, p);
}

fn navigateGraph(self: *Self, hit: Graph.Hit) !void {
    try self.layer.ws.update();
    const d = self.layer.ws.doc();
    const destination = Graph.locate(self.layer, hit, self.click_count >= 2) orelse return;
    const i = switch (destination) {
        .document => return self.selectItem(.doc(self.layer.ws.active)),
        .source => |target| {
            const path = try self.allocator.dupe(u8, target.path);
            defer self.allocator.free(path);
            try self.openFileAt(path, .{ .match = .{ .row = target.row, .col = target.column, .from_buffer = true } });
            self.layer.ws.revealFile();
            return;
        },
        .position => |at| {
            try self.layer.jumpTo(at);
            if (!self.layer.frame.dock.isActive(.doc(self.layer.ws.active))) self.selectItem(.doc(self.layer.ws.active));
            return;
        },
        .import => |index| index,
    };
    const link = d.index.imports.items[i];
    d.jump(link.start);
    const name = link.name(d);
    const zig_source = d.index.lang == .zig or d.index.lang == .zon;
    if (zig_source and std.mem.endsWith(u8, name, ".zig")) {
        const path = if (self.layer.ws.remote() != null)
            try @import("../remote/path.zig").resolveImport(self.allocator, self.layer.ws.folders.paths[0], d.path, name)
        else
            try std.fs.path.resolve(self.allocator, &.{ std.fs.path.dirname(d.path) orelse self.layer.ws.rootFor(d.path), name });
        defer self.allocator.free(path);
        if (self.layer.ws.findEntry(path)) |idx|
            return self.openFileAt(self.layer.ws.entries()[idx].path, .{ .match = .{ .row = 0, .col = 0 } });
    }
    if (self.layer.ws.remote() == null and !d.untitled) {
        if ((d.index.lang == .java or d.index.lang == .python) and link.end > link.start) {
            d.jump(link.end - 1);
        }
        self.selectItem(.doc(self.layer.ws.active));
        return Language.request(self, .definition);
    }
    self.tell(false, "{s} 不在当前项目的文件索引中", .{name});
    if (!self.layer.frame.dock.isActive(.doc(self.layer.ws.active))) self.selectItem(.doc(self.layer.ws.active));
}
fn copyText(self: *Self, message: []const u8) !void {
    try self.put_text(self.window, self.allocator, message);
}

fn toggleBookmark(self: *Self, row: usize) !void {
    try self.layer.ws.doc().toggleMark(row);
    try self.layer.session.saveBookmarks(&self.layer.ws, null);
}

pub fn act(self: *Self, action: Action) anyerror!void {
    const ws = &self.layer.ws;
    const doc = ws.doc();
    self.controls.keyboard = null;
    self.layer.view.last_move = self.time();
    switch (action) {
        .metrics_page => |page| self.monitor.selectPage(page),
        .image_canvas => if (doc.image) |*picture| {
            if (self.click_count == 2) picture.view.activate(.toggle);
        },
        .image_action => |op| if (doc.image) |*picture| picture.view.activate(op),
        .binary => |op| if (doc.binary) |*model| {
            const binary = @import("binary/panel.zig");
            self.layer.visuals.binary.activate(self, op);
            binary.activate(model, op);
            doc.syncBinary();
            if (binary.opensCode(model, op)) {
                self.layer.debug_panel.showFile(doc.uid);
                self.selectItem(.disassembly);
            }
        },
        .start_page => {
            if (!doc.start_page) return;
            self.selectItem(.doc(ws.active));
            if (self.click_count != 2) return;
            self.click_count = 0;
            self.click_time = -5;
            try self.newDraft(.markdown);
        },
        .remote_select, .remote_open, .remote_shell, .remote_tunnel, .remote_proxy, .remote_hit => try RemoteActions.action(self, action),
        .complete => |i| if (ws.remote() != null) try RemoteActions.action(self, action) else try self.layer.language.accept(doc, i),
        .zig_detail => |key| {
            const i = ws.findUid(key.uid) orelse return;
            const source = &ws.tabs.items[i];
            if (source.index.revision != source.revision) return;
            if (key.row >= source.index.zig_notes.lines.items.len) return;
            const note = source.index.zig_notes.at(source, key.row) orelse @import("../editor/zig_notes.zig").Line{};
            const result = source.zig_preview.get(source, key.row);
            if (note.end == 0 and result == null) return;
            self.selectItem(.doc(i));
            self.openOverlay(.language_info, self.controls.pointer);
            const info = &self.overlay.info;
            if (note.end > note.start) info.local(source, .{ .start = note.start, .end = note.end }) else info.clear();
            if (result) |res| if (res.sample) |sample| {
                info.reflection(source.text()[res.start..res.end], sample.details, sample.example_line);
                return;
            } else info.server(res.raw);
            const trZig = @import("../strings.zig").tr;
            if (info.signature().len == 0) info.server(source.line(key.row));
            info.addNotes(switch (note.kind) {
                .type_value => trZig(.zig_type),
                .type_function => trZig(.zig_factory),
                else => trZig(.zig_ct),
            });
        },
        .language_hit => |i| try Language.hit(self, i),
        .debug_item => |item| try DebugPanel.activate(self, item),
        .git => |item| try @import("git_panel.zig").act(self, item),
        .breakpoint => |row| try DebugPanel.toggle(self, row),
        .view => |idx| {
            if (idx == self.layer.views.current and self.click_count == 2) return self.command(.rename_view);
            try self.layer.views.request(.{ .select = idx });
        },
        .layer => |idx| if (idx < self.layers.len) return self.queueLayer(self.layers.list[idx], false),
        .layer_preview => |idx| {
            if (idx >= self.layers.len) return;
            self.deck.selection = idx;
            if (self.click_count == 2) return self.queueLayer(self.layers.list[idx], false);
        },
        .search_item => |item| try self.layer.search_panel.act(self, item),
        .target_row => |row| try self.layer.targets.picker.pick(self, row),
        .build_item => |item| {
            if (self.layer.targets.browser.mode == item.mode) try self.layer.targets.browser.act(self, item.op);
        },
        .launch_item => |item| try self.layer.targets.editor.actAs(self, item.kind, item.op),
        .search_scope => |scope| {
            self.overlay.scope = scope;
            self.overlay.filter(ws);
        },
        .jump => |where| {
            const symbol = @import("search/query.zig").lookup(ws, where) orelse return;
            const path = if (where.open) ws.tabs.items[where.file].path else ws.entries()[where.file].path;
            try self.jumpToSymbol(if (where.open) where.file else null, path, symbol);
        },
        .toolbar => |hit| {
            if (self.overlay.toolbar.activate(hit)) |cmd| {
                self.overlay.close();
                return self.command(cmd);
            }
        },
        .result => |i| {
            if (i >= self.overlay.count) return;
            const choice = self.overlay.results[i];
            self.overlay.close();
            return self.act(choice);
        },
        .command => |cmd| return self.command(cmd),
        .font_size => return self.command(.reset_font),
        .setting_select => |field| self.layer.settings.selector.open(self, field),
        .select_row => |i| try self.layer.settings.selector.commit(self, i),
        .dismiss_select => self.layer.settings.selector.close(),
        .editor_option => |change| try Preferences.changeEditor(self, change),
        .light_mode => |mode| try Preferences.commit(self, .light_mode, mode),
        .typography => |change| {
            try ui.Typography.commit(change, self);
            self.layer.settings.panel.keepVisible(switch (change) {
                .size => .ui_size,
                .interface => .ui_font,
                .editor => .editor_font,
            });
        },
        .language_group => |target| switch (target.section) {
            .colors => self.layer.colors_panel.select(target.lang),
            .paths => self.layer.language_panel.select(target.lang),
        },
        .language_path => |change| try @import("preferences/language_panel.zig").edit(self, change),
        .format_setting => |op| try @import("preferences/format_panel.zig").activate(self, op),
        .color_part, .color_role, .color_preset, .color_opacity, .color_bold, .color_italic, .color_reset, .choose_role => try self.layer.colors_panel.act(self, action),
        .setting => |target| self.layer.settings.panel.activate(target),
        .shortcut => |target| try self.layer.settings.editShortcut(self, target.index, target.op),
        .status => |item| {
            if (item == .terminal) return self.command(.terminal);
            if (item == .browser or item == .performance) return self.toggleDrawer(item);
            if (self.layer.frame.dock.isActive(item)) return self.closeItem(item);
            self.selectItem(item);
        },
        .bar_visible => |edge| {
            self.layer.frame.status.toggle(edge);
            self.layer.settings.panel.keepVisible(.{ .bar = edge });
            self.desk.invalidate();
        },
        .placement => |assignment| {
            self.layer.frame.status.place(assignment.item, assignment.place);
            self.layer.settings.panel.keepVisible(.{ .placement = assignment.item });
            self.desk.invalidate();
        },
        .data_path => |selection| try CacheActions.copyPath(self, selection),
        .dock => |a| switch (a) {
            .tab => |it| self.selectItem(it),
            .group => |id| {
                const node = &self.layer.frame.dock.nodes[id];
                if (node.kind == .tabs) self.selectItem(node.kind.tabs.current);
            },
            .close => |it| try self.closeItem(it),
            .close_group => |id| try self.closeGroup(id),
            .return_group => |id| return self.rejoin(id),
            .zoom => |id| self.zoom(id),
            .menu => |id| self.dockMenu(id, self.controls.pointer),
            else => return,
        },
        .entry => |i| {
            if (i >= ws.entries().len) return;
            const e = &ws.entries()[i];
            if (e.folder) self.layer.browser.enter(i) else try self.openFile(e.path);
        },
        .browser => |item| {
            if (item == .remove_root) return WorkspaceActions.remove(self, item.remove_root);
            if (self.layer.browser.activate(ws.mutableEntries(), item, self.click_count == 2)) |i| try self.openFile(ws.entries()[i].path);
        },
        .terminal => |item| try Terminal.activate(self, item),
        .graph_node => |i| try self.navigateGraph(.{ .node = i }),
        .graph_step => |forward| try self.navigateGraph(.{ .step = forward }),
        .panel_info => |kind| self.layer.panel_info.toggle(kind),
        .graph_expand => |expand| {
            self.layer.visuals.classes.setDepth(expand);
            self.layer.visuals.presented = null;
            self.layer.graph.reset();
        },
        .graph_mode => |mode| {
            const visuals = &self.layer.visuals;
            if (visuals.presented == std.hash.Wyhash.hash(doc.uid, doc.path) and visuals.modes.choose(doc.uid, mode)) {
                visuals.presented = null;
                self.desk.invalidate();
            }
        },
        .tab => |i| {
            if (i >= ws.tabs.items.len) return;
            self.selectItem(.doc(i));
        },
        .close => |i| try self.closeItem(.doc(i)),
        .symbol => |i| {
            try ws.update();
            if (i >= ws.doc().index.symbols.items.len) return;
            const sym = ws.doc().index.symbols.items[i];
            try self.layer.jumpTo(sym.start);
            self.selectItem(.doc(ws.active));
        },
        .mark => |i| {
            const mark = Bookmarks.target(ws, i) orelse return;
            if (mark.tab) |index| {
                const from = JumpPoint.capture(doc);
                self.selectItem(.doc(index));
                ws.doc().jump(ws.doc().startOf(mark.row));
                try self.layer.rememberJump(from);
            } else {
                try self.openFileAt(mark.path, .{ .match = .{ .row = mark.row, .col = 0 } });
            }
        },
        .remove_mark => |i| {
            try Bookmarks.remove(ws, i);
            try self.layer.session.saveBookmarks(ws, null);
        },
        .diagnostic => |i| {
            if (doc.index.revision != doc.revision or i >= doc.index.issues.items.len) return;
            try self.copyText(doc.index.issueMessage(i));
        },
        .copy_issue => |i| {
            const item = self.layer.problems.model.at(doc, i) orelse return;
            try self.copyText(item.message);
        },
        .refresh_problems => {
            if (!doc.isText() or doc.start_page) return;
            doc.index.invalidate();
            try ws.update();
            try self.layer.language.manager.refreshDiagnostics(ws, null);
        },
        .problems_scroll, .refactor_scroll => {},
        .refactor_row => |i| try self.layer.refactor.visit(self, i),
        .output_scroll => {},
        .output_tab => |tab| self.layer.output.tab = tab,
        .copy_output => {
            const job = self.layer.output.current();
            if (job.lines.items.len == 0) return;
            const text = try job.outputText(self.allocator);
            defer self.allocator.free(text);
            try self.copyText(text);
        },
        .copy_notification => |i| {
            const history = &self.overlay.notifications;
            if (i >= history.count or !history.at(i).failed) return;
            try self.copyText(history.at(i).text());
        },
        .issue, .jump_output => |i| {
            const item = if (action == .issue)
                self.layer.problems.model.at(doc, i) orelse return
            else
                self.layer.output.current().diagnostics.at(ws, i) orelse return;
            switch (item.unit) {
                .byte => try self.openFileAt(item.path, .{ .match = .{ .row = item.row, .col = item.col } }),
                .visual => {
                    const from = JumpPoint.capture(doc);
                    if (item.uid) |uid| {
                        const tab = ws.findUid(uid) orelse return;
                        if (ws.tabs.items[tab].revision != item.revision) return;
                        self.selectItem(.doc(tab));
                    } else try self.openFile(item.path);
                    const dest = ws.doc();
                    dest.jump(dest.at(@min(item.row, dest.lineCount() -| 1), item.col));
                    try self.layer.rememberJump(from);
                },
            }
        },
        .gutter => |i| try self.toggleBookmark(i),
        .related => |i| try Language.related(self, i),
        .run_entry => |i| try Builds.runEntry(self, i),
        .fold => |i| try doc.fold(i, .toggle),
        else => return,
    }
    self.cue(.select);
}

pub fn toggleDrawer(self: *Self, it: Item) void {
    const m = &self.layer.frame.dock;
    if (!m.isActive(it)) {
        self.selectItem(it);
        return;
    }
    const list = m.nodes[m.find(it).?].tabs().slice();
    for (list) |entry| switch (entry) {
        .browser, .terminal, .output, .problems, .performance, .cache, .debugger, .git => {},
        else => {
            m.hide(it);
            self.layoutChanged();
            return;
        },
    };
    m.collapse(m.find(it).?);
    self.layoutChanged();
}
fn arrangeCommand(self: *Self, cmd: Command) !void {
    const m = &self.layer.frame.dock;
    const id = self.overlay.target;
    const ws = &self.layer.ws;
    switch (cmd) {
        .layout_graph, .layout_studio, .layout_code, .layout_reset => {
            if (cmd == .layout_reset) self.layer.frame.status = .{};
            self.layer.frame.preset = switch (cmd) {
                .layout_graph => .graph,
                .layout_code => .code,
                .layout_reset => self.layer.views.active().initialPreset(),
                else => .studio,
            };
            Panels.reset(m, self.layer.frame.preset, ws.tabs.items.len, ws.active);
            if (self.layer.frame.preset == .terminal) self.selectItem(.terminal) else self.layer.terminal.setFocus(false);
        },
        .tabs_top, .tabs_left, .tabs_right => m.setTabPosition(id, switch (cmd) {
            .tabs_top => .top,
            .tabs_left => .left,
            .tabs_right => .right,
            else => unreachable,
        }),
        .layout_save => {
            try self.layer.session.saveLayout(self.layer);
            self.layer.cache.usage.refresh();
            self.tell(false, "已保存项目布局", .{});
            self.cue(.confirm);
            return;
        },
        .layout_load => {
            self.layer.session.loadLayout(self.layer) catch |err| {
                if (err != error.FileNotFound) return err;
                self.tell(false, "当前项目还没有已保存的布局", .{});
                return;
            };
            self.tell(false, "已恢复项目布局", .{});
        },
        else => {
            if (id >= Dock.max_nodes or m.nodes[id].kind != .tabs) return;
            const n = &m.nodes[id];
            const it = n.tabs().current;
            const ok = switch (cmd) {
                .float_tab => blk: {
                    const at = self.surface.screenPoint(.{ .x = n.bounds.x + 44, .y = n.bounds.y + 35 });
                    const b = ui.rect(ui.f(at.x), ui.f(at.y), std.math.clamp(n.bounds.width, 440, 900), std.math.clamp(n.bounds.height, 316, 695));
                    break :blk m.move(it, .{ .target = Dock.invalid, .side = .floating, .preview = b });
                },
                .dock_tab => return self.rejoin(id),
                .pin_window => {
                    if (n.floating == null) return;
                    n.pinned = !n.pinned;
                    m.custom = true;
                    self.desk.invalidate();
                    return;
                },
                .split_right, .split_down => m.move(it, .{ .target = id, .side = if (cmd == .split_right) .right else .bottom }),
                .group_zoom => return self.zoom(id),
                else => unreachable,
            };
            if (!ok) {
                self.tell(false, "无法拆分，请从包含多个标签的停靠区拖动", .{});
                return;
            }
            self.selectItem(it);
        },
    }
    self.layoutChanged();
    self.cue(.slide);
}
pub fn adjustFont(self: *Self, steps: i32) !void {
    const previous = self.layer.view.font_size;
    self.layer.view.font_size = ui.Typography.EditorSize.clamp(previous + ui.f(steps));
    try self.commitFont(previous);
}

/// Preview while dragging. Commit a single preference change on release.
pub fn commitFont(self: *Self, previous: f32) !void {
    const view = &self.layer.view;
    if (view.font_size == previous) return;
    errdefer view.font_size = previous;
    try Preferences.savePreview(self);
    Preferences.applyFontSize(self, view.font_size);
}

pub fn command(self: *Self, cmd: Command) anyerror!void {
    const ws = &self.layer.ws;
    const doc = ws.doc();
    const frame = &self.layer.frame;
    const m = &frame.dock;
    const overlay = &self.overlay;
    if (Toolbar.titleCommand(overlay.mode) == cmd and overlay.owner == self.surface.group) {
        overlay.close();
        return;
    }
    self.controls.keyboard = null;
    self.layer.view.last_move = self.time();
    if (cmd == .search_panel and overlay.mode == .search) try self.layer.search_panel.capture(self);
    if (cmd != .find_next and cmd != .find_prev and cmd != .notifications_clear) overlay.close();
    // Commands invoked from a menu or the palette bypass keyboard focus.
    if (!doc.isText()) switch (cmd) {
        .save, .save_as, .copy_path => if (doc.start_page) return,
        .undo, .redo => if (doc.binary == null) return,
        .go_to => {
            if (doc.binary) |*model| @import("binary/panel.zig").activate(model, .go);
            return;
        },
        .larger, .smaller => if (doc.image) |*picture| return picture.view.activate(if (cmd == .larger) .zoom_in else .zoom_out),
        .check,
        .format_document,
        .toggle_bookmark,
        .debug_breakpoint,
        .cut,
        .copy,
        .paste,
        .select_all,
        .comment,
        .duplicate_line,
        .fold_block,
        .unfold_block,
        .fold_all,
        .unfold_all,
        .find,
        .find_next,
        .find_prev,
        .remote_definition,
        .remote_completion,
        .language_hover,
        .language_references,
        => return,
        else => {},
    };
    switch (cmd) {
        .new_file => try self.newDraft(.zig),
        .new_project => try @import("files/new_project.zig").show(self),
        .jump_back, .jump_forward => return self.replayJump(cmd == .jump_forward),
        .remote_hub, .remote_quick, .remote_add, .remote_reload, .remote_config, .remote_reconnect, .remote_disconnect, .remote_ports, .remote_matches, .remote_servers, .remote_search, .remote_files, .remote_folder, .remote_delete, .remote_rename, .remote_abort, .remote_proxy_add, .remote_proxies, .remote_metrics, .remote_forward => try RemoteActions.execute(self, cmd),
        // Retain the existing command IDs so saved keyboard bindings still work.
        .remote_definition, .remote_completion => if (ws.remote() != null) try RemoteActions.execute(self, cmd) else try Language.request(self, if (cmd == .remote_definition) .definition else .completion),
        .language_hover => try Language.request(self, .hover),
        .language_references => try Language.request(self, .references),
        .rename_symbol => @import("editor/rename.zig").show(self),
        .rename_apply, .rename_cancel => try self.layer.refactor.action(self, cmd),
        .language_symbols => {
            self.openOverlay(.search, ui.none);
            overlay.scope = .symbols;
            overlay.filter(ws);
        },
        .language_restart => self.layer.language.manager.restart(ws),
        .debugger, .disassembly, .git => self.selectItem(Item.fromCommand(cmd).?),
        .search_panel => self.selectItem(.search_panel),
        .targets => self.selectItem(.targets),
        .target_programs, .target_tests, .target_configs => {
            self.layer.targets.page(if (cmd == .target_configs) null else if (cmd == .target_tests) .tests else .build);
            self.selectItem(.targets);
        },
        .pick_variant, .pick_target => {
            if (ws.remote() != null) return error.LocalBuildOnly;
            try Builds.ensure(self.layer);
            self.menu(if (cmd == .pick_variant) .variant_pick else .target_pick, cmd);
        },
        .run_target => try Builds.dispatch(self, .run),
        .stop_program, .stop_tests => {
            Builds.stopLaunch(self.layer, if (cmd == .stop_tests) .tests else .build);
            self.desk.invalidate();
        },
        .debug_target, .debug_start, .debug_restart, .debug_pause, .debug_stop, .debug_over, .debug_into, .debug_out, .debug_over_instruction, .debug_into_instruction, .debug_breakpoint, .debug_location => try DebugPanel.command(self, cmd),
        .open => try Documents.choose(self),
        .save, .save_as => {
            _ = try Documents.save(self, self.layer, ws.active, cmd == .save_as);
            return;
        },
        .close_tab => if (self.preferenceFocus()) |item| return self.closeItem(item) else return self.act(.{ .close = ws.active }),
        .next_tab, .prev_tab => {
            const n = ws.tabs.items.len;
            return self.act(.{ .tab = if (cmd == .next_tab) (ws.active + 1) % n else (ws.active + n - 1) % n });
        },
        .layer_overview => return self.overview(),
        .new_view => try self.layer.views.request(.duplicate),
        .close_view => try self.layer.views.request(.close),
        .prev_view, .next_view => self.layer.views.step(cmd == .prev_view),
        .rename_view => {
            self.openOverlay(.rename_view, ui.none);
            var title: [72]u8 = undefined;
            self.overlay.append(ws, self.layer.views.active().displayName(&title));
            self.overlay.select_all = true;
        },
        .new_layer => return self.openSource(.{ .sibling = ws }),
        .project_layer, .add_folders => return WorkspaceActions.pick(self, cmd == .add_folders),
        .open_workspace => return WorkspaceActions.open(self),
        .save_workspace => _ = try WorkspaceActions.saveAs(self, self.layer),
        .remove_folder => return WorkspaceActions.remove(self, self.layer.browser.rootIndex(ws.entries())),
        .close_layer => {
            if (self.layers.len < 2) {
                self.tell(false, "请至少保留一个工作层", .{});
                return;
            }
            const i = if (self.deck.open) self.deck.selection else self.layers.index(self.layer);
            const closing = self.layers.list[i];
            if (!try Documents.confirmLayer(self, closing)) return;
            if (closing == self.layer) return self.queueLayer(self.layers.list[if (i == 0) 1 else i - 1], true);
            self.retireLayer(closing);
            self.controls.begin(self.time());
            self.deck.selection = @min(i, self.layers.len - 1);
            self.deck.position = ui.f(self.deck.selection);
            self.deck.n = 0;
            self.deck.planes = @splat(null);
            self.desk.invalidate();
        },
        .rotate_layers => self.deck.rotate(),
        .enter_layer => if (self.deck.open) return self.queueLayer(self.layers.list[self.deck.selection], false),
        .next_layer, .prev_layer => {
            if (self.layers.len == 1) return self.overview();
            const i = self.layers.index(self.layer);
            const step: usize = if (cmd == .next_layer) 1 else self.layers.len - 1;
            return self.queueLayer(self.layers.list[(i + step) % self.layers.len], false);
        },
        .main_menu, .file_menu, .edit_menu, .view_menu, .build_menu, .panel_menu, .layout_menu => self.menu(Toolbar.titleMode(cmd).?, cmd),
        .search_all => {
            for (ws.tabs.items) |*tab| try tab.index.update(tab);
            self.openOverlay(.search, ui.none);
        },
        .more => self.menu(.more, cmd),
        .tabs_menu => self.openOverlay(.tabs, ui.none),
        .close_group => return self.closeGroup(overlay.target),
        .pin_tab => {
            const group = overlay.target;
            if (group >= Dock.max_nodes or m.nodes[group].kind != .tabs) return;
            const index = m.nodes[group].kind.tabs.current.document() orelse return;
            const tab = &ws.tabs.items[index];
            if (!tab.start_page) tab.pinned = !tab.pinned;
        },
        .close_unpinned => return self.closeUnpinned(),
        .layout_graph, .layout_studio, .layout_code, .layout_reset, .layout_save, .layout_load, .float_tab, .dock_tab, .pin_window, .split_right, .split_down, .group_zoom, .tabs_top, .tabs_left, .tabs_right => return self.arrangeCommand(cmd),
        .commands => self.openOverlay(.commands, ui.none),
        .quick_open => self.openOverlay(.quick, ui.none),
        .find => self.openOverlay(.find, ui.none),
        .go_to => self.openOverlay(.go_to, ui.none),
        .find_next, .find_prev => {
            _ = doc.findMatching(overlay.value(), cmd == .find_prev, false, ws.matching);
        },
        .dismiss => {
            overlay.close();
            return;
        },
        .language_zh, .language_en => try Preferences.commit(self, .language, if (cmd == .language_en) .en else .zh),
        .theme_dark, .theme_light => try Preferences.commit(self, .theme, if (cmd == .theme_light) .light else .dark),
        .style_mica, .style_matte, .style_minimal => try Preferences.commit(self, .render_style, switch (cmd) {
            .style_mica => .mica,
            .style_matte => .matte,
            .style_minimal => .minimal,
            else => unreachable,
        }),
        .notifications => {
            self.toasts.dismissAll();
            self.openOverlay(.notifications, ui.none);
        },
        .notifications_clear => {
            overlay.notifications.clear();
        },
        .pin_bottom, .pin_left, .pin_right, .pin_none => {
            const item = overlay.pin_target orelse return;
            frame.status.place(item, switch (cmd) {
                .pin_bottom => .bottom,
                .pin_left => .left,
                .pin_right => .right,
                .pin_none => .none,
                else => unreachable,
            });
            self.desk.invalidate();
        },
        .status_settings => {
            self.selectItem(.settings);
            self.layer.settings.showBars();
        },
        .code_colors => self.selectItem(.code_colors),
        .language_paths => {
            if (!m.isActive(.language_paths)) {
                self.layer.language_panel.select(@import("../languages/registry.zig").Language.detect(doc.path));
                self.layer.language_panel.show(.service);
            }
            self.selectItem(.language_paths);
        },
        .format_settings => {
            self.layer.language_panel.select(null);
            self.selectItem(.language_paths);
        },
        .settings => {
            self.selectItem(.settings);
            self.layer.settings.panel.focusSearch();
        },
        .menu_search_auto, .menu_search_on, .menu_search_off => try Preferences.commit(self, .menu_search, switch (cmd) {
            .menu_search_auto => .auto,
            .menu_search_on => .on,
            .menu_search_off => .off,
            else => unreachable,
        }),
        .undo, .redo => try doc.undo(cmd == .redo),
        .format_document => try self.layer.formatting.start(self),
        .copy, .cut => {
            const row = doc.rowAt(doc.caret.pos);
            const selected = doc.caret.selected();
            const a = doc.startOf(row);
            const b = doc.startOf(row + 1);
            const bytes = if (selected) doc.selection() else doc.text()[a..b];
            if (bytes.len == 0) return;
            try self.put_text(self.window, self.allocator, bytes);
            if (cmd == .cut) {
                if (!selected) doc.select(a, b);
                try doc.insert("");
            }
        },
        .paste => {
            const pasted = try Win.desktop.getText(self.window, self.allocator);
            defer self.allocator.free(pasted);
            try doc.paste(pasted);
        },
        .select_all => doc.select(0, doc.content.items.len),
        .comment => try doc.indentLines(false, true),
        .duplicate_line => try doc.duplicateLine(),
        .sidebar, .panel, .performance => self.toggleDrawer(Item.fromCommand(cmd).?),
        .cache => {
            overlay.close();
            self.selectItem(.cache);
        },
        .cache_change, .cache_default => try CacheActions.choose(self, cmd == .cache_default),
        .cache_refresh => self.layer.cache.usage.refresh(),
        .terminal, .new_terminal, .new_cmd, .split_terminal, .next_terminal, .prev_terminal, .close_terminal => try Terminal.execute(self, cmd),
        .pause_metrics => self.monitor.pause(),
        .reset_metrics => self.monitor.clear(),
        .explorer, .outline, .bookmarks, .details, .graph, .output, .problems, .refactor, .reveal_file => {
            self.selectItem(if (cmd == .reveal_file) .browser else Item.fromCommand(cmd).?);
            if (cmd == .reveal_file) Browser.locate(&self.layer.browser, ws);
            if (cmd == .problems) self.layer.problems.scroll.offset = 0;
        },
        .refresh => {
            try self.layer.refreshFiles();
            if (ws.remote() == null) self.tell(false, "工作区目录已刷新", .{});
        },
        .nav_back, .nav_forward, .nav_up, .nav_home, .asset_view, .asset_filter => {
            self.layer.browser.navigate(ws.entries(), Browser.navigation(cmd));
        },
        .graph_reset => Graph.input(self.layer, .reset),
        .graph_in, .graph_out => {
            const b = self.layer.graph.bounds;
            Graph.input(self.layer, .{ .zoom = .{ .factor = if (cmd == .graph_in) 1.17 else 1.0 / 1.17, .point = .{ .x = ui.cx(b), .y = ui.cy(b) } } });
        },
        .outline_filter => self.layer.inspector.filtering = true,
        .symbol_view => {
            self.layer.inspector.functions = !self.layer.inspector.functions;
            self.layer.inspector.symbol_first = 0;
        },
        .copy_path => {
            if (!doc.untitled and !doc.start_page) try self.copyText(doc.path);
        },
        .copy_browser_path => {
            if (overlay.browser_path.items.len != 0) try self.copyText(overlay.browser_path.items);
        },
        .delete_browser_file => {
            if (overlay.browser_path.items.len != 0) try WorkspaceActions.deleteFile(self, overlay.browser_path.items);
        },
        .toggle_details => self.layer.inspector.details_open = !self.layer.inspector.details_open,
        .expand_outline => self.layer.inspector.expanded = !self.layer.inspector.expanded,
        .toggle_bookmark => try self.toggleBookmark(doc.rowAt(doc.caret.pos)),
        .fold_block, .unfold_block, .fold_all, .unfold_all => try doc.fold(doc.rowAt(doc.caret.pos), switch (cmd) {
            .fold_block => .collapse,
            .unfold_block => .expand,
            .fold_all => .collapse_all,
            .unfold_all => .expand_all,
            else => unreachable,
        }),
        .collapse => {
            ws.files.collapseAll();
            self.layer.browser.tree_first = 0;
        },
        .clear_output => self.layer.output.current().clear(),
        .show_output => self.selectItem(.output),
        .stop_task => self.layer.output.current().stop(),
        .build, .check => {
            if (cmd == .build and ws.remote() == null) return Builds.dispatch(self, .build);
            if (cmd == .check and (!std.mem.endsWith(u8, doc.path, ".zig") or doc.untitled)) {
                self.tell(true, "请先将当前文件保存为 .zig", .{});
                return;
            }
            if (cmd == .check and doc.dirty()) {
                self.tell(true, "当前文件有未保存的更改，请先保存", .{});
                return;
            }
            self.layer.output.tab = .build;
            _ = m.select(.output);
            if (ws.remote()) |remote| {
                if (remote.state != .online) return error.RemoteOffline;
                if (remote.writing()) return error.RemoteSavePending;
                try self.layer.output.build.startRemote(remote.connection, if (cmd == .check) ws.relative(doc.path) else null, api.GetTickCount64());
            } else try self.layer.output.build.start(self.layers.storage, self.process.environ_map, &self.language_settings.values, self.layer.workingDirectory(), if (cmd == .check) doc.path else null, api.GetTickCount64());
        },
        .focus => {
            const id = m.find(.doc(ws.active)) orelse return;
            if (m.zoom != id and !m.isActive(.doc(ws.active))) self.selectItem(.doc(ws.active));
            self.zoom(id);
            overlay.close();
        },
        .auto_save => try Preferences.changeEditor(self, .{ .save = if (self.editor_options.auto_save == .off) self.editor_options.save_preference else .off }),
        .word_wrap => try Preferences.changeEditor(self, .{ .wrap = if (self.editor_options.wrap == .off) self.editor_options.wrap_preference else .off }),
        .multi_row_tabs => try Preferences.changeEditor(self, .{ .rows = if (self.editor_options.multi_row_tabs) 1 else self.editor_options.tab_rows }),
        .minimap => try Preferences.commit(self, .minimap, !self.layer.view.minimap),
        .sound => {
            try Preferences.commit(self, .sound, self.sound.unavailable or !self.sound.enabled);
            self.cue(.select);
            if (self.sound.unavailable) self.tell(true, "音频设备不可用", .{});
            return;
        },
        .animation => try Preferences.commit(self, .minimize_motion, !self.layer.view.reduced),
        .larger, .smaller => try self.adjustFont(if (cmd == .larger) 1 else -1),
        .reset_font => {
            const previous = self.layer.view.font_size;
            self.layer.view.font_size = ui.Typography.EditorSize.initial;
            try self.commitFont(previous);
        },
        .minimize => {
            _ = api.ShowWindow(self.window.hwnd, api.SW_MINIMIZE);
            return;
        },
        .maximize => {
            self.window.toggleMaximize();
            return;
        },
        .quit => {
            _ = api.PostMessageW(self.desk.main.window.hwnd, api.WM_CLOSE, 0, 0);
            return;
        },
    }
    switch (cmd) {
        .undo, .redo, .copy, .cut, .paste, .select_all, .comment, .duplicate_line => {},
        .quick_open, .commands, .sidebar, .panel, .settings, .code_colors, .language_paths, .focus, .bookmarks, .outline, .explorer, .output, .problems => self.cue(.slide),
        else => self.cue(.select),
    }
}

fn switchView(self: *Self, now: f32) !void {
    // A detached HWND may have initiated the switch. Retire it only from
    // the outer timer after the original input callback has returned.
    self.layer.host.cancel();
    self.layer.language.cancel();
    self.layer.views.active().jumps.pending = null;
    self.overlay.close();
    self.desk.closeTools();
    self.layer.git_ui.restore(&self.layer.frame.dock);
    try self.layer.views.apply(self.layer);
    self.layer.host.slots = @splat(null);
    self.controls.begin(now);
    self.controls.pressed = null;
    self.controls.keyboard = null;
    self.controls.previous = null;
    self.controls.update(ui.none, now);
    self.drag_word = null;
    self.click_count = 0;
    self.click_time = -5;
    self.last_title = null;
    self.layer.view.last_move = now;
    self.desk.startAnimation(now, 0.24);
    self.desk.invalidate();
    self.cue(.slide);
    if (self.layer.views.active().terminal.focused and !self.layer.terminal.hasSession())
        try Terminal.activate(self, .{ .open = .powershell });
}

fn overview(self: *Self) void {
    if (self.deck.open) return self.queueLayer(self.layer, false);
    if (self.deck.pending != null) return;
    self.overlay.close();
    self.clearFilters();
    self.layer.host.cancel();
    self.shift_tap.cancel();
    self.desk.main.controls.keyboard = null;
    self.desk.main.controls.modal();
    if (self.window != self.desk.main.window) _ = api.SetForegroundWindow(self.desk.main.window.hwnd);
    self.deck.show(self.layers.index(self.layer), self.time());
    self.desk.primary.capture_slot = self.layer.slot;
    self.desk.startAnimation(self.time(), 0.48);
    self.desk.main.request();
    self.cue(.slide);
}
pub fn openLayer(self: *Self, path: []const u8) !void {
    return self.openSource(.{ .path = path });
}
pub fn openSource(self: *Self, source: Layers.Source) !void {
    if (self.deck.pending != null) return;
    const target = try self.layers.add(self.process, source);
    target.ws.matching.ignore_case = self.editor_options.ignore_case;
    errdefer self.layers.remove(target);
    target.view.font_size = self.layer.view.font_size;
    target.view.reduced = self.layer.view.reduced;
    target.view.minimap = self.layer.view.minimap;
    target.session.loadLayout(target) catch |err| if (err != error.FileNotFound) self.report(err);
    if (target.ws.initial_issue) |err| self.report(err);
    self.queueLayer(target, false);
}
fn retireLayer(self: *Self, layer: *Layer) void {
    if (self.desk.primary.planes) |*planes| planes.retire[layer.slot] = true;
    self.layers.remove(layer);
}
fn queueLayer(self: *Self, target: *Layer, remove: bool) void {
    if (self.deck.pending != null) return;
    self.layer.views.active().jumps.pending = null;
    self.layer.host.cancel();
    self.overlay.close();
    self.clearFilters();
    self.shift_tap.cancel();
    self.deck.pending = .{ .layer = target, .remove = remove };
    if (!self.deck.open and !remove) self.desk.primary.capture_slot = self.layer.slot;
    if (self.window != self.desk.main.window) _ = api.SetForegroundWindow(self.desk.main.window.hwnd);
    self.desk.main.request();
}
/// Defer switching until the outer timer. Neither a tool's event handler nor
/// the stack of a modal file dialog can outlive its native window this way.
fn switchLayer(self: *Self, now: f32) !void {
    const request = self.deck.pending.?;
    const old = self.layer;
    const target = request.layer;
    self.desk.closeTools();
    self.deck.enter(&self.layers, old, target, self.theme, now, old.view.reduced or request.remove);
    target.view.reduced = old.view.reduced;
    if (target.ws.remote() != null and !request.remove) self.rememberWorkspace();
    self.layer = target;
    if (request.remove) self.retireLayer(old);
    self.overlay.close();
    self.controls.begin(now);
    self.controls.update(ui.none, now);
    self.controls.pressed = null;
    self.controls.keyboard = null;
    self.controls.previous = null;
    self.drag_word = null;
    self.click_time = -5;
    self.click_count = 0;
    self.last_title = null;
    self.layer.view.last_move = now;
    self.layer.view.caret.valid = false;
    try self.reload();
    if (self.deck.flight != null) self.desk.primary.capture_slot = target.slot;
    self.desk.startAnimation(now, 0.52);
    self.desk.invalidate();
    self.cue(.slide);
}
