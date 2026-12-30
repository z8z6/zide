//! Application policy and background completion. Panel widgets never start
//! programs during drawing, and opening a project never runs a build script.
const std = @import("std");
const api = @import("win").api;
const App = @import("../app.zig");
const Layer = @import("../layers.zig").Layer;
const m = @import("../../build/model.zig");
const Manager = @import("../../build/manager.zig");
const Commands = @import("../../build/commands.zig");
const Launch = @import("../../build/launch.zig");
const Job = @import("../../editor/build_job.zig");
const Target = @import("../../build/target.zig");
const Debug = @import("../debug/panel.zig");
const Entry = @import("../../build/entry.zig");
const Doc = @import("../../editor/document.zig");
const Documents = @import("../files/document_actions.zig");
const Action = Commands.Action;
const Str = m.Str;

pub fn scope(layer: *Layer) Manager.Scope {
    return .{ .roots = layer.ws.folders.paths, .workspace = layer.ws.folders.file };
}
pub fn ensure(layer: *Layer) !void {
    if (layer.ws.remote() != null or layer.ws.folders.paths.len == 0) return;
    const manager = &layer.builds;
    if (manager.matches(scope(layer))) return;
    if (manager.active != null or manager.pending != null) manager.clear();
    try manager.refresh(layer.allocator, layer.output.build.io, scope(layer), "");
}
pub fn refresh(layer: *Layer) !void {
    const mgr = &layer.builds;
    try mgr.refresh(layer.allocator, layer.output.build.io, scope(layer), if (mgr.current()) |ctx| ctx.key else "");
}
pub fn tabFor(op: Action) Job.Tab {
    return switch (op) {
        .test_one, .test_all, .tests => .tests,
        .run => .run,
        else => .build,
    };
}
pub fn show(layer: *Layer, tab: Job.Tab) void {
    layer.output.tab = tab;
    _ = layer.frame.dock.select(.output);
}
fn fail(layer: *Layer, tab: Job.Tab, msg: Str) void {
    const job = layer.output.get(tab);
    if (job.future != null) return;
    job.clear();
    job.success = false;
    var lines = std.mem.tokenizeAny(u8, msg, "\r\n");
    while (lines.next()) |line| job.log(if (std.unicode.utf8ValidateSlice(line)) line else "[non-UTF-8 output]") catch break;
    show(layer, tab);
}

/// Configuration is the only build action that precedes target selection.
pub fn configure(app: *App) !void {
    const layer = app.layer;
    const mgr = &layer.builds;
    if (layer.ws.remote() != null) return error.LocalBuildOnly;
    if (mgr.busy() != null) return error.DiscoveryInProgress;
    if (layer.output.build.future != null) return error.BuildInProgress;
    try configureContext(app, mgr.current() orelse return error.NoBuildEntry);
}

fn configureContext(app: *App, ctx: m.Context) !void {
    const layer = app.layer;
    const book = layer.builds.book() orelse return error.NoBuildEntry;
    var scratch = std.heap.ArenaAllocator.init(app.allocator);
    defer scratch.deinit();
    const command = try Commands.prepare(scratch.allocator(), app.process.io, app.process.environ_map, book, ctx, .configure, null);
    try submit(app, .build, .{ .command = command, .context = ctx });
}

fn submit(app: *App, tab: Job.Tab, invocation: Launch.Invocation) !void {
    const layer = app.layer;
    const job = layer.output.get(tab);
    job.submit(app.layers.storage, app.process.environ_map, &app.language_settings.values, invocation.command, api.GetTickCount64()) catch |err| {
        fail(layer, tab, @errorName(err));
        return err;
    };
    show(layer, tab);
    if (tab == .tests) {
        if (invocation.context) |ctx| try job.report.begin(layer.allocator, ctx, invocation.item);
    }
    app.desk.invalidate();
}

fn sourceIndex(layer: *const Layer, doc: *const Doc) ?usize {
    if (doc.untitled or layer.ws.remote() != null or doc.index.entries.items.items.len == 0) return null;
    const kind: m.Kind = switch (doc.index.lang) {
        .zig => .zig,
        .c, .cpp, .cmake => .cmake,
        else => return null,
    };
    const book = layer.builds.book() orelse return null;
    return Entry.context(book, doc.path, kind);
}

pub fn hints(layer: *const Layer, doc: *const Doc) @import("../../editor/entry_points.zig").Hints {
    const i = sourceIndex(layer, doc) orelse return .{};
    const ctx = layer.builds.book().?.entries.items[i];
    // Do not enumerate large File API models during paint. Their source
    // membership is resolved on demand by the discovery worker.
    const item = if (ctx.targets.len <= 128 and doc.index.lang != .cmake) Entry.program(ctx, doc.path, null) else null;
    const label = if (item) |t| ctx.label(t.name) else "";
    if (ctx.kind == .cmake) return .{ .program = true, .tests = true, .program_name = label };
    const build_script = std.ascii.eqlIgnoreCase(doc.name(), "build.zig");
    var has_run = build_script;
    for (ctx.targets) |t| if (t.runnable) {
        has_run = true;
        break;
    };
    return .{ .program = has_run, .tests = build_script or ctx.tests.len > 0, .filter = ctx.zig_test_filter, .program_name = label, .test_step = if (Entry.testStep(ctx)) |t| t.name else "" };
}

pub fn runEntry(app: *App, row: usize) !void {
    try runSource(app, row, false);
}

fn runSource(app: *App, row: usize, resumed: bool) !void {
    const layer = app.layer;
    const mgr = &layer.builds;
    const ws = &layer.ws;
    const doc = ws.doc();
    try doc.index.update(doc);
    const point = doc.index.entries.at(row) orelse return;
    if ((mgr.busy() != null and mgr.busy() != .scan) or mgr.queued != null or mgr.source_request != null) return error.DiscoveryInProgress;
    const mode: m.Mode = if (point.testing()) .tests else .build;
    if (mgr.after_build != null or launchActive(layer, mode) or layer.output.build.future != null) return error.BuildInProgress;
    if (!try Documents.saveForTask(app, layer)) return;
    const origin = Manager.SourceRequest{ .uid = doc.uid, .revision = doc.revision, .row = row, .mode = mode, .configured = resumed };
    if (mgr.script_changed and mgr.busy() == null) try refresh(layer);
    if (mgr.busy() == .scan) {
        mgr.source_request = origin;
        return;
    }
    const index = sourceIndex(layer, doc) orelse return choose(app);
    const book = mgr.book().?;
    const ctx = book.entries.items[index];
    const name = point.name(doc.text());
    var pin = m.Pin{ .key = ctx.key, .target = name, .mode = mode };
    switch (point.kind) {
        .program, .testcase => if (name.len == 0) return choose(app),
        .zig_test => {
            const t = Entry.testStep(ctx) orelse {
                mgr.select(index);
                layer.targets.page(.tests);
                layer.targets.browser.follow(.{ .key = ctx.key, .mode = .tests });
                return choose(app);
            };
            pin.target = t.name;
            if (ctx.zig_test_filter) pin.test_filter = name;
        },
        .main => {
            mgr.select(index);
            const related = mgr.owners(doc.path);
            const t = Entry.program(ctx, doc.path, related) orelse {
                if (ctx.kind == .cmake and (!ctx.targets_complete or ctx.stale) and !resumed) {
                    try mgr.activate(.{ .key = ctx.key });
                    try configureContext(app, ctx);
                    mgr.after_build = .{ .task = .run, .mode = .build, .revision = mgr.choice_revision, .source = origin };
                    return;
                }
                if (ctx.kind == .cmake and ctx.reply_dir.len != 0 and related == null) {
                    try mgr.related(doc.path);
                    mgr.source_request = origin;
                    return;
                }
                layer.targets.page(.build);
                layer.targets.browser.follow(.{ .key = ctx.key });
                layer.targets.browser.related = related != null;
                return choose(app);
            };
            pin.target = t.name;
        },
    }
    try mgr.activate(pin);
    layer.targets.browser.follow(pin);
    try dispatch(app, .run);
}

fn choose(app: *App) void {
    app.selectItem(.targets);
    app.tell(false, "请先选择构建入口和目标", .{});
}

fn onlyProject(book: *const m.Catalog) ?m.Context {
    var candidate: ?m.Context = null;
    var unconfigured: ?m.Context = null;
    var multiple = false;
    for (book.entries.items) |ctx| {
        if (ctx.kind == .cmake and !ctx.configured) {
            if (ctx.managed_variant and m.eq(ctx.config, "Debug")) {
                if (unconfigured != null) multiple = true;
                unconfigured = ctx;
            }
            continue;
        }
        if (ctx.kind == .zig and ctx.config.len != 0) continue;
        if (ctx.kind == .custom) continue;
        if (candidate != null) return null;
        candidate = ctx;
    }
    return candidate orelse if (!multiple) unconfigured else null;
}

/// All buttons and shortcuts come here. Neither a search result nor a
/// previously debugged executable can silently override the current choice.
pub fn dispatch(app: *App, task: m.Task) !void {
    if (app.layer.ws.remote() != null) return error.LocalBuildOnly;
    const layer = app.layer;
    try ensure(layer);
    const mgr = &layer.builds;
    if (mgr.busy() == null and mgr.queued == null and mgr.after_build == null and mgr.source_request == null) {
        if (mgr.book()) |book| if (book.find(book.settings.active.key)) |index| {
            const ctx = book.entries.items[index];
            const doc = layer.ws.doc();
            if ((ctx.kind == .cmake or ctx.kind == .zig) and m.inside(ctx.root, doc.path)) {
                switch (doc.index.lang) {
                    .zig, .c, .cpp, .cmake => if (!try Documents.saveForTask(app, layer)) return,
                    else => {},
                }
            }
        };
        if (mgr.script_changed) try refresh(layer);
    }
    return perform(app, task, .{});
}

/// Bind Stop to the launch itself. Changing the visible output tab or the
/// selected target must never redirect a stop to a different process.
pub fn running(layer: *const Layer) ?m.Mode {
    if (layer.builds.source_request) |source| return source.mode;
    if (layer.builds.queued) |q| if (q.task == .run) return q.mode;
    if (layer.builds.after_build) |b| if (b.task == .run) return b.mode;
    const output = &layer.output;
    if (output.tests.future != null and (output.run.future == null or output.tests.started > output.run.started)) return .tests;
    if (output.run.future != null) return .build;
    return null;
}

/// A dock controls its own launch channel even when both channels are busy.
pub fn launchActive(layer: *const Layer, mode: m.Mode) bool {
    if (layer.builds.source_request) |source| if (source.mode == mode) return true;
    if (layer.builds.queued) |q| if (q.task == .run and q.mode == mode) return true;
    if (layer.builds.after_build) |b| if (b.task == .run and b.mode == mode) return true;
    return if (mode == .tests) layer.output.tests.future != null else layer.output.run.future != null;
}

pub fn stopLaunch(layer: *Layer, mode: m.Mode) void {
    const mgr = &layer.builds;
    if (mgr.source_request) |source| if (source.mode == mode) {
        mgr.source_request = null;
        return;
    };
    if (mgr.queued) |q| if (q.task == .run and q.mode == mode) {
        // Let the catalog refresh finish, but never launch the program.
        mgr.queued = null;
        return;
    };
    if (mgr.after_build) |b| if (b.task == .run and b.mode == mode) {
        mgr.after_build = null;
        layer.output.build.stop();
        return;
    };
    layer.output.get(if (mode == .tests) .tests else .run).stop();
}

const Progress = struct { built: bool = false, probed: bool = false, configured: bool = false };

fn perform(app: *App, task: m.Task, progress: Progress) !void {
    const layer = app.layer;
    const mgr = &layer.builds;
    if (task == .debug and layer.debug_session.adapter != null) return error.DebugSessionActive;
    if (mgr.queued != null or mgr.source_request != null) return error.DiscoveryInProgress;
    if (mgr.after_build != null) return error.BuildInProgress;
    if (mgr.busy() == .scan and !progress.built) {
        mgr.queued = .{ .task = task, .mode = if (mgr.book()) |catalog| catalog.settings.active.mode else .build };
        return;
    }
    if (mgr.busy() != null) return error.DiscoveryInProgress;
    const book = mgr.book() orelse return choose(app);
    if (book.settings.active.empty()) {
        // Preserve Ctrl+Shift+B on a single unambiguous build root.
        if (task != .build) return choose(app);
        const ctx = onlyProject(book) orelse return choose(app);
        try mgr.activate(Target.row(ctx, .build, null, false));
    }
    const pin = book.settings.active;
    const index = book.find(pin.key);
    const native = if (index) |i| mgr.nativeFor(i) else null;
    if (index) |i| {
        const ctx = book.entries.items[i];
        if (ctx.kind == .cmake and (!ctx.configured or (ctx.stale and !progress.configured) or (task != .build and !ctx.targets_complete and !pin.generator))) {
            if (progress.configured) return error.NoCodeModel;
            if (layer.output.build.future != null) return error.BuildInProgress;
            // A newly suggested pin lives in memory until the first user action.
            // Keep this exact choice across the configure/rescan boundary.
            try mgr.activate(pin);
            try configureContext(app, ctx);
            mgr.after_build = .{ .task = task, .mode = pin.mode, .revision = mgr.choice_revision };
            return;
        }
        // Literal Zig steps are already complete enough to launch directly.
        // Asking for --list-steps first compiles the build runner with no
        // visible progress and needlessly evaluates the project twice.
        const direct = ctx.kind == .zig and pin.target.len > 0 and ctx.contains(pin.mode, pin.target);
        const need_list = !direct and (pin.mode == .tests or (pin.target.len > 0 and ctx.kind != .cmake)) and !ctx.complete(pin.mode);
        if (!progress.probed and ctx.kind != .custom and (need_list or (pin.generator and native == null))) {
            try mgr.probeAt(app.layers.storage, app.process.environ_map, pin.mode, i);
            mgr.queued = .{ .task = task, .mode = pin.mode, .built = progress.built, .configured = progress.configured };
            return;
        }
    }
    const target = try Target.resolve(book, native);
    const tab: Job.Tab = if (task == .build) .build else if (pin.mode == .tests) .tests else .run;
    if (task != .debug and layer.output.get(tab).future != null) return error.BuildInProgress;
    var arena = std.heap.ArenaAllocator.init(app.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = app.process.io;
    const env = app.process.environ_map;
    const build: ?Launch.Invocation = if (task == .build) try target.build(a, io, env, book) else if (!progress.built) try target.beforeRun(a, io, env, book) else null;
    if (build) |invocation| {
        if (layer.output.build.future != null) return error.BuildInProgress;
        try submit(app, .build, invocation);
        mgr.after_build = if (task == .build) null else .{ .task = task, .mode = pin.mode, .revision = mgr.choice_revision };
        return;
    }
    if (task == .debug) {
        // CTest suppresses the command if the binary didn't exist at discovery.
        // Refresh once after building and keep the original continuation.
        if (!progress.probed and target.profile.program.len == 0) {
            if (target.item) |t| if (t.test_info) |info| if (info.command.len == 0) {
                try mgr.probeAt(app.layers.storage, env, .tests, index.?);
                mgr.queued = .{ .task = task, .mode = pin.mode, .built = progress.built, .configured = progress.configured };
                return;
            };
        }
        return Debug.start(app, try target.debug(a, io, env, book));
    }
    const invocation = target.run(a, io, env, book) catch |err| {
        fail(layer, tab, @errorName(err));
        return err;
    };
    try submit(app, tab, invocation);
}

fn finish(app: *App, layer: *Layer, event: Manager.Completed) !void {
    const mgr = &layer.builds;
    const queued = mgr.queued;
    mgr.queued = null;
    const source = mgr.source_request;
    mgr.source_request = null;
    if (event.err) |err| {
        if (event.kind == .probe or event.kind == .generator) {
            const output = mgr.failureOutput();
            fail(layer, if (event.mode == .tests) .tests else .build, if (output.len > 0) output else @errorName(err));
        }
        return err;
    }
    if (event.kind == .scan) {
        layer.targets.reported_scan = false;
        layer.targets.reported_entry = null;
    }
    if (layer != app.layer) return;
    if (source) |pending| {
        const doc = layer.ws.doc();
        if (pending.uid != doc.uid or pending.revision != doc.revision) return;
        return runSource(app, pending.row, pending.configured);
    }
    if (queued) |request| {
        try perform(app, request.task, .{ .built = request.built, .probed = event.kind != .scan, .configured = request.configured });
    }
}

/// Passive discovery may finish while the dock is closed. Surface its
/// diagnostics once when the catalog or the chosen entry becomes visible.
fn reportCatalog(app: *App, layer: *Layer) void {
    if (layer != app.layer or !layer.frame.dock.isActive(.targets)) return;
    const manager = &layer.builds;
    const book = manager.book() orelse return;
    const panel = &layer.targets;
    if (!panel.reported_scan) {
        panel.reported_scan = true;
        if (book.invalid_settings) {
            app.tell(true, "构建配置无效，请检查 .zide 中的配置文件", .{});
        } else if (book.warning.len != 0) {
            app.tell(true, "扫描构建入口时遇到问题  ·  {s}", .{book.warning});
        }
    }
    if (book.invalid_settings or panel.reported_entry == manager.index) return;
    panel.reported_entry = manager.index;
    const ctx = manager.current() orelse return;
    if (ctx.problem.len > 0) app.tell(true, "构建配置  {s}  ·  {s}", .{ ctx.title, ctx.problem });
}

pub fn tick(app: *App, layer: *Layer) !void {
    const mgr = &layer.builds;
    if (layer.ws.remote() == null) {
        if ((mgr.active != null or mgr.pending != null) and !mgr.matches(scope(layer))) {
            mgr.clear();
            layer.targets.reset(layer.allocator);
        }
        // The title strip needs a snapshot even when the dock is closed.
        // Passive discovery reads metadata only. Probes stay user initiated.
        if (layer == app.layer and mgr.problem == null)
            try ensure(layer);
        if (mgr.poll()) |event| {
            if (event.kind == .scan and event.err == null) mgr.book().?.tools = &app.language_settings.values;
            app.desk.invalidate();
            try finish(app, layer, event);
        }
        reportCatalog(app, layer);
        const browser = &layer.targets.browser;
        if (layer == app.layer and layer.frame.dock.isActive(.targets) and !layer.targets.configuring and browser.mode == .build and try mgr.inspect(browser.selectedItem(layer))) app.desk.invalidate();
        if ((mgr.refresh_after_build or mgr.script_changed) and mgr.busy() == null and mgr.queued == null and mgr.after_build == null and layer.output.build.future == null) {
            mgr.refresh_after_build = false;
            if (mgr.active != null) try refresh(layer);
        }
    }
    for ([_]Job.Tab{ .build, .tests, .run }) |tab| {
        const job = layer.output.get(tab);
        const success = try job.poll(api.GetTickCount64()) orelse continue;
        const next = if (tab == .build) mgr.after_build else null;
        if (job.purpose == .configure and success and !job.cancelled) {
            if (next == null) mgr.refresh_after_build = true;
            layer.language.manager.reconfigure(&layer.ws, .clangd);
        }
        if (tab == .build) mgr.after_build = null;
        if (!job.remote) for (app.layers.items()) |other| other.cache.usage.refresh();
        if (layer == app.layer) {
            if (next) |request| {
                if (success and !job.cancelled) {
                    if (request.revision == mgr.choice_revision) {
                        if (job.purpose == .configure) {
                            const pin = mgr.book().?.settings.active;
                            try mgr.refreshFor(layer.allocator, app.process.io, scope(layer), request.mode, pin.key);
                            if (request.source) |origin| {
                                mgr.source_request = origin;
                                mgr.source_request.?.configured = true;
                            } else mgr.queued = .{ .task = request.task, .mode = request.mode, .configured = true };
                        } else try perform(app, request.task, .{ .built = true });
                    } else app.tell(false, "目标已更改，已取消启动", .{});
                    app.desk.invalidate();
                    continue;
                }
            }
            if (job.cancelled) app.tell(false, "已停止", .{}) else if (success) {
                app.tell(false, "任务完成", .{});
                app.cue(.confirm);
            } else app.tell(true, "任务失败，请查看输出", .{});
        }
        app.desk.invalidate();
    }
}
