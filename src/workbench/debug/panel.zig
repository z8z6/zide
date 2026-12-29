//! View and commands for each layer's LLDB session. Source and assembly use
//! the selected frame; moving the text caret never changes the stopped PC.
const translate = @import("../../strings.zig").tr;
const std = @import("std");
const ui = @import("../interface.zig");
const App = @import("../app.zig");
const Layer = @import("../layers.zig").Layer;
const Info = @import("../panel_info.zig");
const Builds = @import("../targets/actions.zig");
const Target = @import("../../build/target.zig");
const m = @import("../../build/model.zig");
const Session = @import("../../debugger/session.zig");
const Doc = @import("../../editor/document.zig");
const Workspace = @import("../../editor/workspace.zig");
const JumpPoint = @import("../editor/jump_history.zig").Point;
const model = Session.model;
const Scheme = @import("../../editor/colors.zig");
const syntax = @import("../../editor/syntax.zig");
const path = std.fs.path;
const Panel = @This();
const FileView = @import("../../editor/binary/disassembly.zig");
const rect = ui.rect;
const f = ui.f;
const right = ui.right;
const bottom = ui.bottom;
const Canvas = ui.Canvas;
const Rect = ui.Rect;
const row_h: f32 = 22;
const bar_h: f32 = 32;

pub const Page = enum {
    frames,
    variables,
    registers,
    breakpoints,
    console,
    fn title(self: Page) []const u8 {
        return switch (self) {
            .frames => "调用栈",
            .variables => "变量",
            .registers => "寄存器",
            .breakpoints => "断点",
            .console => "控制台",
        };
    }
    fn icon(self: Page) ui.Icon {
        return switch (self) {
            .frames => .call_stack,
            .variables => .variable,
            .registers => .registers,
            .breakpoints => .dot,
            .console => .terminal,
        };
    }
};
pub const Action = union(enum) {
    page: Page,
    threads,
    thread: i64,
    frame: usize,
    variable: i64,
    breakpoint: usize,
    remove: usize,
    instruction: usize,
    file_instruction: usize,
    file_page: bool,
    toggle_source,
    bytes,
    clear,
    center,
};

page: Page = .variables,
inline_values: @import("values.zig") = .{},
picking_thread: bool = false,
stack_bounds: Rect = .{},
stack_first: usize = 0,
list_first: usize = 0,
asm_first: usize = 0,
center_pc: bool = true,
offline: FileView = .{},
file_uid: ?u64 = null,
showing_file: bool = false,
no_source: bool = false,
show_bytes: bool = true,
console_revision: u64 = 0,
last_epoch: u64 = 0,
last_state: model.State = .idle,

pub fn wheel(self: *Panel, it: ui.Dock.Item, p: ui.Point, delta: f32) void {
    const first = if (it == .disassembly) &self.asm_first else if (self.stack_bounds.contains(p)) &self.stack_first else &self.list_first;
    const n = @max(1, ui.index(@abs(delta) * 3));
    if (delta < 0) first.* -|= n else first.* +|= n;
    if (it == .disassembly) self.center_pc = false;
}
fn local(a: std.mem.Allocator, file: []const u8) ![]const u8 {
    const name = try std.mem.replaceOwned(u8, a, file, "\\", "/");
    @import("../../remote/path.zig").validateRoot(name, true) catch return error.InvalidDebugTarget;
    std.mem.replaceScalar(u8, name, '/', '\\');
    return name;
}
/// Validate the line before changing the active tab. A stale PDB can point
/// past the end of a readable file, or at a file that no longer exists.
fn activateSource(ws: *Workspace, location: model.Source) !void {
    if (!location.valid()) return error.InvalidDebugSource;
    var scratch = std.heap.ArenaAllocator.init(ws.allocator);
    defer scratch.deinit();
    const name = try local(scratch.allocator(), location.file);
    if (ws.findTab(name)) |i| {
        if (!hasLine(&ws.tabs.items[i], location.line)) return error.InvalidDebugSource;
        return ws.activate(i);
    }
    if (ws.tabs.items.len >= Workspace.max_documents) return error.TooManyTabs;
    const stat = try std.Io.Dir.cwd().statFile(ws.io, name, .{});
    if (stat.kind != .file) return error.InvalidDebugSource;
    var source = try Doc.load(ws.allocator, ws.io, name);
    if (!hasLine(&source, location.line)) {
        source.deinit();
        return error.InvalidDebugSource;
    }
    try ws.adopt(source);
}
fn hasLine(doc: *const Doc, line: usize) bool {
    // A terminating newline creates a virtual empty editor row.
    return line > 0 and line <= doc.lineCount() and doc.startOf(line - 1) < doc.text().len;
}
fn navigate(app: *App, location: model.Source, mode: enum { manual, follow }) !void {
    const layer = app.layer;
    const previous = layer.ws.active;
    const from = if (mode == .manual) JumpPoint.capture(layer.ws.doc()) else null;
    try activateSource(&layer.ws, location);
    layer.showDocument(previous);
    app.changedTab();
    app.selectItem(.doc(layer.ws.active));
    const doc = layer.ws.doc();
    doc.jump(doc.startOf(location.line - 1));
    if (mode == .manual) try layer.rememberJump(from);
    app.desk.invalidate();
}

pub fn poll(app: *App, layer: *Layer) !void {
    const session = &layer.debug_session;
    const panel = &layer.debug_panel;
    session.on_failure = .{ .context = app, .send = struct {
        fn send(context: *anyopaque, message: []const u8) void {
            const workbench: *App = @ptrCast(@alignCast(context));
            workbench.tell(true, "LLDB  ·  {s}", .{message});
        }
    }.send };
    defer session.on_failure = null;
    const changed = try session.poll();
    if (panel.last_state != session.state) {
        panel.last_state = session.state;
        if (session.state == .failed or session.state == .exited) {
            panel.page = .console;
            panel.list_first = 0;
        }
    }
    if (panel.last_epoch != session.epoch) {
        panel.last_epoch = session.epoch;
        panel.file_uid = null;
        panel.center_pc = true;
        panel.no_source = false;
        if (panel.page == .variables or panel.page == .registers) panel.list_first = 0;
        if (session.selected == 0) panel.stack_first = 0;
    }
    if (layer != app.layer) return;
    if (session.follow and session.state == .paused and !app.deck.open and app.overlay.mode == .none) {
        session.follow = false;
        if (session.frame()) |frame| {
            panel.no_source = false;
            panel.center_pc = true;
            navigate(app, frame.source, .follow) catch |err| {
                if (err == error.OutOfMemory) return err;
                panel.no_source = true;
                app.selectItem(.disassembly);
            };
            app.desk.invalidate();
        }
    }
    try panel.inline_values.update(session, &layer.ws);
    if (changed) {
        if (panel.page == .registers and session.scopes.len > 0) try session.loadRegisters();
        app.desk.invalidate();
    }
}

pub fn toggle(app: *App, row: usize) !void {
    const ws = &app.layer.ws;
    if (ws.remote() != null) return error.RemoteDebugUnsupported;
    const doc = ws.doc();
    if (doc.untitled or row >= doc.lineCount()) return error.InvalidBreakpoint;
    try app.layer.debug_session.toggle(doc.path, row + 1);
    app.desk.invalidate();
}

pub fn start(app: *App, spec: Target.Debug) !void {
    const layer = app.layer;
    const session = &layer.debug_session;
    try session.configureLaunch(spec.program, spec.cwd, spec.arguments, spec.environment);
    session.native_main = spec.native_main;
    app.selectItem(.debugger);
    layer.debug_panel.page = .variables;
    layer.debug_panel.picking_thread = false;
    try session.start();
    app.desk.invalidate();
}

/// Importing an exe or a JSON launch descriptor creates a reusable target.
/// A subsequent F5 always uses the same selection as the main toolbar.
pub fn importProgram(app: *App, profile: m.Launch) !void {
    const mgr = &app.layer.builds;
    const book = mgr.book() orelse return error.NoWorkspace;
    const profiles = book.settings.run_configs;
    var arena = std.heap.ArenaAllocator.init(app.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var value = profile;
    var n: usize = 2;
    while (profiles.find(value.name)) |idx| : (n += 1) {
        const previous = profiles.items[idx];
        if (previous.before_build == value.before_build and previous.key.len == 0 and
            m.samePath(value.program, previous.program) and m.samePath(value.cwd, previous.cwd) and
            m.eq(value.arguments, previous.arguments) and m.eq(value.environment, previous.environment))
        {
            return mgr.activate(.configured(.run, previous));
        }
        value.name = try std.fmt.allocPrint(a, "{s} ({d})", .{ profile.name, n });
    }
    try @import("../../build/launch.zig").validate(value);
    try mgr.saveProfiles(.run, try profiles.update(a, "", value));
}

fn choose(app: *App) !bool {
    try Builds.ensure(app.layer);
    if (app.layer.builds.busy() != null) return error.DiscoveryInProgress;
    const session = &app.layer.debug_session;
    if (session.adapter != null) return error.DebugSessionActive;
    var scratch = std.heap.ArenaAllocator.init(app.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const root = app.layer.workingDirectory();
    const bin = try path.join(a, &.{ root, "zig-out", "bin" });
    const initial = path.dirname(session.target) orelse if (std.Io.Dir.cwd().statFile(app.process.io, bin, .{})) |info|
        (if (info.kind == .directory) bin else root)
    else |_|
        root;
    const selected = try @import("../dialogs.zig").debugTarget(app, initial) orelse return false;
    defer app.allocator.free(selected);
    const file = try local(a, selected);
    if (std.ascii.endsWithIgnoreCase(file, ".json")) {
        // An optional, explicitly chosen launch profile. There is no
        // automatic execution of project configuration or shell commands.
        const Profile = struct {
            program: []const u8,
            cwd: ?[]const u8 = null,
            args: []const []const u8 = &.{},
        };
        const raw = try std.Io.Dir.cwd().readFileAlloc(app.process.io, file, a, .limited(65536));
        const config = std.json.parseFromSliceLeaky(Profile, a, raw, .{}) catch return error.InvalidDebugTarget;
        const program = try local(a, try path.resolveAlloc(a, &.{ root, config.program }));
        const cwd = try local(a, try path.resolveAlloc(a, &.{ root, config.cwd orelse "." }));
        const cmdline: m.Command = .{ .purpose = .run, .cwd = cwd, .argv = config.args };
        try importProgram(app, .{ .name = path.basename(file), .program = program, .cwd = cwd, .arguments = try cmdline.text(a) });
    } else try importProgram(app, .{ .name = path.basename(file), .program = file, .cwd = root });
    app.desk.invalidate();
    return true;
}

pub fn command(app: *App, cmd: ui.Command) !void {
    const layer = app.layer;
    if (layer.ws.remote() != null) return error.RemoteDebugUnsupported;
    const session = &layer.debug_session;
    const panel = &layer.debug_panel;
    switch (cmd) {
        .debug_target => {
            app.selectItem(.debugger);
            _ = try choose(app);
        },
        .debug_start, .debug_restart => {
            if (cmd == .debug_start and session.state == .paused) {
                try session.step(.run);
            } else if (session.adapter != null) {
                if (cmd == .debug_restart) try session.stop(true);
            } else try Builds.dispatch(app, .debug);
        },
        .debug_pause => try session.pause(),
        .debug_stop => try session.stop(false),
        .debug_over => try session.step(.over),
        .debug_into => try session.step(.into),
        .debug_out => try session.step(.out),
        .debug_over_instruction => try session.step(.over_instruction),
        .debug_into_instruction => try session.step(.into_instruction),
        .debug_breakpoint => try toggle(app, layer.ws.doc().location().row),
        .debug_location => {
            session.follow = true;
            panel.center_pc = true;
        },
        else => unreachable,
    }
    app.desk.invalidate();
}
pub fn activate(app: *App, item: Action) !void {
    const session = &app.layer.debug_session;
    const self = &app.layer.debug_panel;
    switch (item) {
        .page => |page| {
            self.page = page;
            self.list_first = 0;
            if (page == .registers) try session.loadRegisters();
            if (page == .console) self.console_revision = 0;
        },
        .threads => {
            self.picking_thread = !self.picking_thread;
            self.stack_first = 0;
        },
        .thread => |id| {
            self.picking_thread = false;
            self.stack_first = 0;
            try session.selectThread(id);
        },
        .frame => |i| try session.selectFrame(i),
        .variable => |ref| try session.toggleVariable(ref),
        .breakpoint, .remove => |i| {
            if (i >= session.breakpoints.items.len) return;
            const bp = session.breakpoints.items[i];
            if (item == .remove) try session.toggle(bp.source.file, bp.source.line) else try navigate(app, bp.source, .manual);
        },
        .file_instruction, .file_page => {
            const doc = app.layer.ws.doc();
            const bin = if (doc.binary) |*value| value else return;
            if (!self.usesFile(doc, liveSession(session)) or self.offline.uid != doc.uid or
                self.offline.revision != bin.revision or self.offline.cursor != bin.cursor) return;
            if (item == .file_instruction) {
                bin.jump(self.offline.offset(item.file_instruction) orelse return);
            } else {
                bin.jumpCode(self.offline.adjacent(bin, item.file_page) orelse return);
            }
            doc.syncBinary();
            // When the editor shares a dock group with disassembly the
            // destination is hidden. Keep both panes visible in split layouts.
            const source = ui.Dock.Item.doc(app.layer.ws.active);
            if (item == .file_instruction and !app.layer.frame.dock.isActive(source)) app.selectItem(source);
        },
        .toggle_source => {
            self.file_uid = if (self.showing_file) null else app.layer.ws.doc().uid;
            self.center_pc = true;
        },
        .instruction => |i| {
            if (i >= session.disassembly.items.len) return;
            const loc = session.disassembly.items[i].source;
            if (loc.valid()) try navigate(app, loc, .manual);
        },
        .clear => session.console.clear(session.a),
        .bytes => self.show_bytes = !self.show_bytes,
        .center => self.center_pc = true,
    }
    app.desk.invalidate();
}

fn button(c: Canvas, b: Rect, cmd: ui.Command, icon: ui.Icon, label: []const u8, enabled: bool, tint: ui.Color) !void {
    if (!enabled) return c.icon(b, icon, 14, ui.alpha(c.colors().muted, 0.42));
    const inner = try c.buttonFace(b, .cmd(cmd), c.tr(label), .{ .profile = .button, .radius = 13 });
    try c.icon(inner, icon, 14, tint);
}

fn status(c: Canvas, b: Rect, session: *Session) !void {
    const colors = c.colors();
    const tone = switch (session.state) {
        .failed => colors.red,
        .running => colors.success,
        .paused, .pausing => colors.gold,
        else => colors.muted,
    };
    const label = if (session.exit_code) |n| try c.format("{s}  {d}", .{ translate(.exit_code), n }) else c.tr(session.state.label());
    try c.fill(rect(b.x + 5, ui.cy(b) - 3, 6, 6), tone, 3);
    try c.fittedTitle(rect(b.x + 17, b.y, b.width - 18, b.height), label, 11.8, .ui, tone);
}
fn toolbar(c: Canvas, b: Rect, session: *Session, remote: bool, current: m.Str) !void {
    const colors = c.colors();
    try c.toolbarSurface(b, 4);
    const paused = session.state == .paused;
    const live = session.adapter != null;
    const running = session.state == .running;
    const buttons: f32 = if (b.width >= 380) 8 else 6;
    const stride: f32 = if (b.width >= 340) 30 else 26;
    const reserved = buttons * stride + 12;
    const target_w = std.math.clamp(b.width - reserved - @as(f32, if (b.width > 490) 104 else 0), 24, 224);
    const target = rect(b.x + 5, b.y + 3, target_w, 26);
    const name = if (live) path.basename(session.target) else if (current.len > 0) current else translate(.select_target);
    if (live or remote) {
        try c.icon(rect(target.x, target.y, 23, target.height), .debug, 16, c.list.theme.iconColor(.debug));
        try c.fittedTitle(rect(target.x + 24, target.y, target.width - 25, target.height), name, 12, .ui, colors.ink);
        _ = try c.hit(target, .block, session.target);
    } else if (target.width >= 95) {
        try c.textButton(target, .cmd(.pick_target), .{ .icon = .crosshair, .label = name });
    } else try c.flatTool(target, .cmd(.pick_target), .crosshair, translate(.select_target), false);
    var x = right(target) + 7;
    const execution = c.list.theme.iconColor(.debug);
    const actions = [_]struct { cmd: ui.Command, icon: ui.Icon, title: []const u8, enabled: bool, color: ui.Color }{
        .{ .cmd = if (running) .debug_pause else .debug_start, .icon = if (running) .pause else if (paused) .play_outline else .debug, .title = if (running) "暂停调试" else if (paused) "继续执行" else "启动调试", .enabled = !live or running or paused, .color = if (running) c.list.theme.iconColor(.pause) else execution },
        .{ .cmd = .debug_stop, .icon = .stop, .title = "停止调试", .enabled = live and session.stop_ms == 0, .color = c.list.theme.iconColor(.stop) },
        .{ .cmd = .debug_over, .icon = .step_over, .title = "单步跳过", .enabled = paused, .color = execution },
        .{ .cmd = .debug_into, .icon = .step_into, .title = "单步进入", .enabled = paused, .color = execution },
        .{ .cmd = .debug_out, .icon = .step_out, .title = "单步跳出", .enabled = paused, .color = execution },
        .{ .cmd = .disassembly, .icon = .instructions, .title = "反汇编", .enabled = true, .color = execution },
        .{ .cmd = .debug_location, .icon = .crosshair, .title = "定位当前指令", .enabled = paused, .color = execution },
        .{ .cmd = .debug_restart, .icon = .refresh, .title = "重新调试", .enabled = (live or current.len > 0) and session.stop_ms == 0, .color = execution },
    };
    for (actions[0..ui.index(buttons)], 0..) |item, i| {
        if (i == 2 or i == 5) x += 3;
        if (x + stride - 4 > right(b)) break;
        try button(c, rect(x, b.y + 3, stride - 4, 26), item.cmd, item.icon, item.title, !remote and item.enabled, item.color);
        x += stride;
    }
    if (right(b) - x > 75) {
        const width = @min(116, right(b) - x - 3);
        try status(c, rect(right(b) - width, b.y, width, b.height), session);
    }
}
fn empty(c: Canvas, b: Rect, icon: ui.Icon, title: []const u8) !void {
    if (b.height < 20) return;
    const w = @min(b.width - 16, c.font(.ui, 12).width(title) + 25);
    const x = ui.cx(b) - w * 0.5;
    const y = ui.cy(b) - 11;
    try c.icon(rect(x, y, 18, 22), icon, 15, c.colors().muted);
    try c.fittedTitle(rect(x + 24, y, w - 24, 22), title, 12, .ui, c.colors().sub);
}
fn visible(first: *usize, b: Rect, count: usize) usize {
    return visibleRows(first, b, count, row_h);
}
fn visibleRows(first: *usize, b: Rect, count: usize, height: f32) usize {
    const page = @max(1, ui.index(b.height / height));
    first.* = @min(first.*, count -| page);
    return @min(first.* + page + 1, count);
}
fn lineRect(b: Rect, i: usize) Rect {
    return rect(b.x + 4, b.y + f(i) * row_h, b.width - 8, row_h);
}
fn thumb(c: Canvas, b: Rect, first: usize, count: usize) !void {
    return rowThumb(c, b, first, count, row_h);
}
fn rowThumb(c: Canvas, b: Rect, first: usize, count: usize, height: f32) !void {
    const n = f(count) * height;
    if (b.height >= n or b.height < 24 or count == 0) return;
    const h = @max(16, b.height * b.height / n);
    const y = b.y + (b.height - h) * @min(1, f(first) * height / (n - b.height));
    try c.fill(rect(right(b) - 4, y, 3, h), ui.alpha(c.colors().muted, 0.43), 1.5);
}
fn stack(self: *Panel, canvas: Canvas, b: Rect, session: *Session) !void {
    const c = canvas.clipped(b);
    self.stack_bounds = b;
    const colors = c.colors();
    const head = rect(b.x + 4, b.y + 2, b.width - 8, 24);
    const pick = ui.Action{ .debug_item = .threads };
    var selected_thread: []const u8 = translate(.call_stack);
    for (session.threads) |thread| if (thread.id == session.thread_id) {
        selected_thread = try c.format("{s}  ·  {s}", .{ translate(.threads), thread.name });
        break;
    };
    if (session.threads.len > 0) {
        const hover = try c.hit(head, pick, translate(.select_thread));
        if (self.picking_thread or hover > 0) try c.rowSelection(head, 4);
        try c.icon(rect(right(head) - 20, head.y, 18, head.height), if (self.picking_thread) .up else .down, 12, colors.sub);
    }
    try c.icon(rect(head.x + 3, head.y, 19, head.height), .call_stack, 14, c.list.theme.iconColor(.call_stack));
    try c.fittedTitle(rect(head.x + 27, head.y, head.width - 52, head.height), selected_thread, 12, .ui, colors.ink);
    const body = rect(b.x, b.y + 29, b.width, b.height - 29);
    const area = c.clipped(body);
    const count = if (self.picking_thread) session.threads.len else session.frames.len;
    const last = visible(&self.stack_first, body, count);
    if (count == 0) return empty(area, body, .call_stack, translate(.no_call_stack));
    var hl = area.listHighlight(@src(), .{ .radius = 4 });
    for (self.stack_first..last) |i| {
        const r = lineRect(body, i - self.stack_first);
        const active = if (self.picking_thread) session.threads[i].id == session.thread_id else i == session.selected;
        const tip = if (self.picking_thread) session.threads[i].name else try c.format("{s}\n{s}:{d}", .{ session.frames[i].name, session.frames[i].source.file, session.frames[i].source.line });
        _ = try area.listItem(&hl, r, .{ .debug_item = if (self.picking_thread) .{ .thread = session.threads[i].id } else .{ .frame = i } }, tip);
        if (active) try area.rowSelection(r, 4);
        try area.icon(rect(r.x + 2, r.y, 20, r.height), if (active) .play else if (self.picking_thread) .thread else .function, 12, if (active) colors.gold else colors.muted);
        const source = if (self.picking_thread) model.Source{} else session.frames[i].source;
        const name = if (self.picking_thread) session.threads[i].name else session.frames[i].name;
        const tail = if (source.valid() and r.width > 190) try c.format("{s}:{d}", .{ path.basename(source.file), source.line }) else "";
        const w = @min(r.width * 0.43, area.font(.ui, 11.3).width(tail) + 6);
        try area.fittedTitle(rect(r.x + 24, r.y, r.width - w - 30, r.height), name, 12.1, .code, if (active) colors.ink else colors.sub);
        if (tail.len > 0) try area.fittedTitle(rect(right(r) - w, r.y, w, r.height), tail, 11.3, .ui, colors.muted);
    }
    try hl.paint();
    try thumb(c, body, self.stack_first, count);
}

const VariableRow = struct {
    node: *const model.Variable,
    indent: usize,
    fn collect(a: std.mem.Allocator, out: *std.ArrayList(VariableRow), nodes: []const model.Variable, level: usize, registers: bool) !void {
        for (nodes) |*node| {
            if (level == 0 and node.registers != registers) continue;
            try out.append(a, .{ .node = node, .indent = level });
            if (node.open and level < 24) {
                if (node.children) |children| try collect(a, out, children, level + 1, registers);
            }
        }
    }
};
fn variables(self: *Panel, c: Canvas, b: Rect, session: *Session) !void {
    const colors = c.colors();
    const registers = self.page == .registers;
    var tree: std.ArrayList(VariableRow) = .empty;
    try VariableRow.collect(c.scratch, &tree, session.scopes, 0, registers);
    if (tree.items.len == 0) {
        if (session.state != .paused) return empty(c, b, .debug, if (session.state == .running) translate(.the_program_is_running) else translate(.not_started));
        return empty(c, b, if (registers) .registers else .variable, if (registers) translate(.no_registers_for_this_frame) else translate(.no_variables_for_this_frame));
    }
    const last = visible(&self.list_first, b, tree.items.len);
    var hl = c.listHighlight(@src(), .{ .radius = 4 });
    for (self.list_first..last) |i| {
        const item = tree.items[i];
        const node = item.node;
        const r = lineRect(b, i - self.list_first);
        const x = r.x + @min(f(item.indent) * 13, r.width * 0.38);
        const details = try c.format("{s}  {s}\n{s}", .{ node.name, node.type_name, node.value });
        _ = try c.listItem(&hl, r, if (node.ref > 0) .{ .debug_item = .{ .variable = node.ref } } else .block, details);
        if (node.ref > 0) try c.icon(rect(x, r.y, 15, r.height), if (node.open) .down else .right, 11, colors.sub);
        const title = if (node.loading) try c.format("{s} …", .{node.name}) else node.name;
        const full = item.indent == 0 or (node.value.len == 0 and node.type_name.len == 0);
        const column = if (full) r.width else @max(x - r.x + 50, r.width * 0.37);
        const name_tint = if (item.indent == 0) colors.ink else if (registers) colors.aqua else colors.sky;
        try c.fittedTitle(rect(x + 18, r.y, column - (x - r.x) - 22, r.height), title, 12, if (item.indent == 0) .ui else .code, name_tint);
        if (!full) {
            const type_w: f32 = if (r.width > 340 and node.type_name.len > 0) @min(138, r.width * 0.28) else 0;
            try c.fittedTitle(rect(r.x + column, r.y, r.width - column - type_w - 6, r.height), node.value, 12, .code, if (registers) colors.ink else colors.gold);
            if (type_w != 0) try c.fittedTitle(rect(right(r) - type_w, r.y, type_w - 2, r.height), node.type_name, 11.5, .code, colors.muted);
        }
    }
    try hl.paint();
    try thumb(c, b, self.list_first, tree.items.len);
}

fn contents(self: *Panel, c: Canvas, b: Rect, session: *Session) !void {
    const colors = c.colors();
    switch (self.page) {
        .frames => try self.stack(c, b, session),
        .variables, .registers => try self.variables(c, b, session),
        .console => {
            const log = &session.console;
            if (self.console_revision != log.revision) {
                self.console_revision = log.revision;
                self.list_first = log.len;
            }
            if (log.len == 0) return empty(c, b, .terminal, translate(.no_debug_output));
            const end = visible(&self.list_first, b, log.len);
            for (self.list_first..end) |i| {
                const line = log.at(i);
                const r = lineRect(b, i - self.list_first);
                _ = try c.hit(r, .block, line.text);
                try c.code(rect(r.x + 6, r.y, r.width - 10, r.height), line.text, 12, if (line.err) colors.red else colors.sub);
            }
            try thumb(c, b, self.list_first, log.len);
        },
        .breakpoints => {
            const list = session.breakpoints.items;
            if (list.len == 0) return empty(c, b, .dot, translate(.no_breakpoints));
            const end = visible(&self.list_first, b, list.len);
            var hl = c.listHighlight(@src(), .{ .radius = 4 });
            for (self.list_first..end) |i| {
                const bp = list[i];
                const r = lineRect(b, i - self.list_first);
                _ = try c.listItem(&hl, r, .{ .debug_item = .{ .breakpoint = i } }, bp.source.file);
                const dot = rect(r.x + 7, ui.cy(r) - 4, 8, 8);
                if (bp.verified or session.adapter == null) try c.fill(dot, colors.red, 4) else try c.border(dot, colors.red, 4, colors.field);
                const label = if (bp.resolved() == bp.source.line)
                    try c.format("{s}:{d}", .{ path.basename(bp.source.file), bp.source.line })
                else
                    try c.format("{s}:{d}  →  {d}", .{ path.basename(bp.source.file), bp.source.line, bp.resolved() });
                try c.fittedTitle(rect(r.x + 23, r.y, r.width - 54, r.height), label, 12.2, .code, colors.ink);
                try c.flatTool(rect(right(r) - 22, r.y, 22, r.height), .{ .debug_item = .{ .remove = i } }, .close, translate(.remove_breakpoint), false);
            }
            try hl.paint();
            try thumb(c, b, self.list_first, list.len);
        },
    }
}
pub fn paint(self: *Panel, c: Canvas, b: Rect, layer: *Layer) !void {
    const session = &layer.debug_session;
    const remote = layer.ws.remote() != null;
    if (b.empty()) return;
    const colors = c.colors();
    const top = rect(b.x, b.y, b.width, bar_h);
    try toolbar(c, top, session, remote, if (layer.builds.book()) |book| book.settings.active.display() else "");
    const body = rect(b.x, bottom(top) + 1, b.width, b.height - top.height - 1);
    if (body.empty()) return;
    if (remote) return empty(c, body, .server, translate(.lldb_debugging_is_available_in_local_workspaces));
    const split = body.width >= 500;
    const left: f32 = if (split) std.math.clamp(@floor(body.width * 0.34), 204, 404) else 0;
    self.stack_bounds = .{};
    if (split) {
        const pane = rect(body.x, body.y, left - 1, body.height);
        try c.coat(pane, c.tone(0x1b1b1d, 0xf1f2f5), 4, 0.53);
        try self.stack(c, pane, session);
        if (self.page == .frames) self.page = .variables;
    }
    const tabs = rect(body.x + left + 3, body.y + 2, body.width - left - 6, 25);
    var x = tabs.x;
    const compact = tabs.width < (if (ui.i18n.language() == .en) @as(f32, 431) else 324);
    const pages = [_]Page{ .frames, .variables, .registers, .breakpoints, .console };
    for (pages) |page| {
        if (page == .frames and split) continue;
        const title = c.tr(page.title());
        const w: f32 = if (compact) @min(36, @floor(tabs.width / (if (split) @as(f32, 4) else 5))) else c.font(.ui, 11.8).width(title) + 33;
        const tab = rect(x, tabs.y, w - 1, tabs.height);
        const active = self.page == page;
        const heat = try c.hit(tab, .{ .debug_item = .{ .page = page } }, title);
        if (active) try c.rowSelection(tab, 5) else if (heat > 0) try c.fill(tab, ui.alpha(colors.selected, 0.55 * heat), 5);
        try c.icon(rect(if (compact) ui.cx(tab) - 10 else tab.x + 4, tab.y, 20, tab.height), page.icon(), 13.5, if (page == .breakpoints and session.breakpoints.items.len > 0) colors.red else if (active) c.list.theme.iconColor(page.icon()) else colors.sub);
        if (!compact) try c.label(rect(tab.x + 25, tab.y, w - 26, tab.height), title, 11.8, if (active) colors.ink else colors.sub);
        x += w;
    }
    if (self.page == .console and right(tabs) - x >= 26)
        try c.flatTool(rect(right(tabs) - 25, tabs.y, 25, 25), .{ .debug_item = .clear }, .clear_list, translate(.clear_output), false);
    const list = rect(tabs.x, bottom(tabs) + 3, tabs.width, bottom(body) - bottom(tabs) - 3);
    if (list.empty()) return;
    try self.contents(c.clipped(list), list, session);
}

fn instructionText(c: Canvas, b: Rect, source: []const u8, palette: *const Scheme.Palette) !void {
    const area = c.clipped(b);
    const font = area.font(.code, 12.3);
    var lexer = syntax.Lexer{ .line = source, .lang = .assembly };
    var last: usize = 0;
    var x = b.x;
    while (lexer.next()) |token| {
        // LLDB pads mnemonics to a fixed column. Compact that padding when
        // space is tight, keeping operands readable at the regular type size.
        const gap = font.width(source[last..token.start]);
        x += if (b.width < 320) @min(gap, font.width("  ")) else gap;
        if (x >= right(b)) break;
        const role = Scheme.classify(.assembly, source, token);
        const value = source[token.start..token.end];
        try area.text(rect(x, b.y, right(b) - x, b.height), .{ .face = .code, .value = value, .size = 12.3, .color = palette.color(role), .font_style = palette.font(role) });
        x += font.width(value);
        last = token.end;
    }
}
fn liveSession(session: *const Session) bool {
    return switch (session.state) {
        .idle, .failed, .exited => false,
        else => true,
    };
}

pub fn showFile(self: *Panel, uid: u64) void {
    self.file_uid = uid;
    self.center_pc = true;
}

fn usesFile(self: *const Panel, doc: *const Doc, live: bool) bool {
    return doc.binary != null and (!live or self.file_uid == doc.uid);
}

/// Either pane may paint first, including when detached. Synchronize once
/// per cursor or revision so both panes highlight the same instruction.
fn updateFile(self: *Panel, doc: *const Doc, app: *App, scratch: std.mem.Allocator) !void {
    if (try self.offline.update(doc.allocator, scratch, app.process.io, app.process.environ_map, doc.uid, &doc.binary.?))
        self.center_pc = true;
}

pub fn linkedBytes(self: *Panel, doc: *const Doc, layer: *Layer, app: *App, scratch: std.mem.Allocator) !?FileView.Span {
    if (!layer.frame.dock.isActive(.disassembly) or layer.ws.doc().uid != doc.uid or
        !self.usesFile(doc, liveSession(&layer.debug_session))) return null;
    try self.updateFile(doc, app, scratch);
    return self.offline.instructionSpan();
}

pub fn assembly(self: *Panel, c: Canvas, b: Rect, layer: *Layer, app: *App) !void {
    if (b.empty()) return;
    const session = &layer.debug_session;
    const scheme = &app.code_colors;
    const doc = layer.ws.doc();
    const live = liveSession(session);
    const from_file = self.usesFile(doc, live);
    if (self.showing_file != from_file) {
        self.center_pc = true;
        self.showing_file = from_file;
    }
    const show_info = layer.panel_info.contains(.disassembly);
    if (from_file) return self.fileAssembly(c, b, doc, app, live, show_info);
    const colors = c.colors();
    const header = rect(b.x, b.y, b.width, bar_h);
    try c.toolbarSurface(header, 4);
    const frame = session.frame();
    const controls_w: f32 = if (b.width < 250) 85 else 116;
    const x = right(b) - controls_w;
    const missing = if (self.no_source) translate(.no_source) else null;
    if (x - b.x >= 29) try Info.button(c, rect(b.x + 4, b.y + 3, 24, 26), .disassembly, show_info, missing);
    if (doc.binary != null and x - b.x >= 56)
        try c.flatTool(rect(b.x + 31, b.y + 3, 24, 26), .{ .debug_item = .toggle_source }, .binary_file, translate(.show_file_instructions), false);
    const enabled = frame != null and session.can_step_instruction;
    try button(c, rect(x, b.y + 3, 25, 26), .debug_over_instruction, .step_over, "逐指令跳过", enabled, colors.sub);
    try button(c, rect(x + 28, b.y + 3, 25, 26), .debug_into_instruction, .step_into, "逐指令进入", enabled, colors.sub);
    try c.flatToolGroup(rect(x + 56, b.y + 3, 25, 26), .{ .debug_item = .center }, .crosshair, translate(.show_execution_point), false, .search);
    if (controls_w > 90) try c.flatTool(rect(x + 84, b.y + 3, 26, 26), .{ .debug_item = .bytes }, .machine_code, translate(.show_machine_code), self.show_bytes);
    const area = Info.split(rect(b.x, bottom(header) + 1, b.width, b.height - bar_h - 1), show_info);
    if (area.info) |r| try Info.line(c, r, if (frame) |value| value.name else "LLDB", missing orelse "");
    const body = area.body;
    if (body.empty()) return;
    const data = session.disassembly;
    if (data.current == null) {
        const selected = frame orelse return empty(c, body, .instructions, translate(.no_instructions));
        const pc = selected.pc orelse return empty(c, body, .instructions, translate(.instruction_address_unavailable));
        const message = if (!session.can_disassemble or session.instruction_unavailable) translate(.instruction_unavailable) else translate(.reading_instructions);
        const label = try c.format("0x{x}  ·  {s}", .{ pc, message });
        return empty(c, body, .instructions, label);
    }
    return self.instructionRows(c, b, body, data, scheme, false);
}

fn fileAssembly(self: *Panel, c: Canvas, b: Rect, doc: *Doc, app: *App, live: bool, show_info: bool) !void {
    const bin = &doc.binary.?;
    const colors = c.colors();
    const view = &self.offline;
    try self.updateFile(doc, app, c.scratch);
    const header = rect(b.x, b.y, b.width, bar_h);
    try c.toolbarSurface(header, 4);
    var right_edge = right(header) - 4;
    const buttons = [_]struct { action: ui.Action, icon: ui.Icon, tip: []const u8, enabled: bool = true, active: bool = false }{
        .{ .action = .cmd(.graph), .icon = .section_layout, .tip = translate(.back_to_binary_structure) },
        .{ .action = .{ .debug_item = .toggle_source }, .icon = .debug, .tip = translate(.show_debugger_instructions), .enabled = live },
        .{ .action = .{ .debug_item = .bytes }, .icon = .machine_code, .tip = translate(.show_machine_code), .active = self.show_bytes },
        .{ .action = .{ .debug_item = .center }, .icon = .crosshair, .tip = translate(.show_execution_point) },
        .{ .action = .{ .debug_item = .{ .file_page = true } }, .icon = .right, .tip = translate(.next_instruction_page) },
        .{ .action = .{ .debug_item = .{ .file_page = false } }, .icon = .left, .tip = translate(.previous_instruction_page) },
    };
    for (buttons) |btn| {
        if (!btn.enabled or right_edge - b.x < 55) continue;
        right_edge -= 26;
        const area = rect(right_edge, b.y + 3, 25, 26);
        if (btn.action == .debug_item and btn.action.debug_item == .file_page and
            view.adjacent(bin, btn.action.debug_item.file_page) == null)
        {
            try c.icon(area, btn.icon, 13, colors.dim);
        } else try c.flatTool(area, btn.action, btn.icon, btn.tip, btn.active);
    }
    if (right_edge - b.x >= 28) try Info.button(c, rect(b.x + 4, b.y + 3, 24, 26), .disassembly, show_info, null);
    const area = Info.split(rect(b.x, bottom(header) + 1, b.width, b.height - bar_h - 1), show_info);
    if (area.info) |r| {
        const name = if (bin.info.codeAt(bin.cursor)) |range| range.name else bin.info.format.label();
        const label = try c.format("{s}  ·  {s}  ·  {s}  +0x{X}", .{ name, bin.info.architecture(), translate(.file), bin.cursor });
        try Info.line(c, r, doc.name(), label);
    }
    const body = area.body;
    if (body.empty()) return;
    if (view.error_state) |err| {
        const hint = if (err == error.UnsupportedArchitecture) translate(.disassembly_unavailable_for_this_architecture) else translate(.llvm_disassembler_not_installed_or_incompatible);
        return empty(c, body, .instructions, hint);
    }
    if (view.result.current == null) return empty(c, body, .instructions, translate(.no_instructions_in_this_range));
    return self.instructionRows(c, b, body, view.result, &app.code_colors, true);
}

fn instructionRows(self: *Panel, c: Canvas, b: Rect, body: Rect, data: model.Disassembly, scheme: *const Scheme, from_file: bool) !void {
    const colors = c.colors();
    const area = c.clipped(body);
    // On the default narrow side dock put the address and bytes above
    // the instruction. Otherwise the last operand can disappear offscreen.
    const stacked = b.width < (if (self.show_bytes) @as(f32, 525) else 382);
    const height: f32 = if (stacked) 39 else row_h;
    const addr_size: f32 = if (stacked) 10.8 else 11.3;
    const addr_w = @ceil(area.font(.code, addr_size).width("0x0000000000000000")) + 10;
    const captions = rect(b.x + 4, body.y, b.width - 8, if (stacked) 0 else 21);
    const addr_x = captions.x + 16;
    const bytes_w: f32 = if (!self.show_bytes) 0 else if (stacked)
        @max(0, right(captions) - addr_x - addr_w)
    else
        @min(175, b.width * 0.255);
    const code_x = if (stacked) addr_x else addr_x + addr_w + bytes_w;
    if (!stacked) {
        try area.label(rect(addr_x, captions.y, addr_w, captions.height), translate(.address), 11, colors.muted);
        if (bytes_w > 0) try area.label(rect(addr_x + addr_w, captions.y, bytes_w, captions.height), translate(.machine_code), 11, colors.muted);
        try area.label(rect(code_x, captions.y, right(captions) - code_x, captions.height), translate(.instruction), 11, colors.muted);
    }
    const list = rect(b.x, bottom(captions), body.width, body.height - captions.height);
    if (list.empty()) return;
    if (self.center_pc) {
        self.asm_first = data.current.? -| (ui.index(list.height / height) / 2);
        self.center_pc = false;
    }
    const last = visibleRows(&self.asm_first, list, data.items.len, height);
    const palette = scheme.palette(c.list.theme, .assembly);
    const view = area.clipped(list);
    var hl = view.listHighlight(@src(), .{ .radius = 4 });
    for (self.asm_first..last) |i| {
        const inst = data.items[i];
        const r = rect(list.x + 4, list.y + f(i - self.asm_first) * height, list.width - 8, height);
        const meta_h: f32 = if (stacked) 17 else height;
        const code_y = r.y + (if (stacked) meta_h else 0);
        const current = data.current == i;
        const address_text = try c.format("0x{x}", .{inst.pc});
        const tooltip = if (inst.source.valid()) try c.format("{s}  {s}\n{s}\n{s}:{d}", .{ address_text, inst.bytes, inst.text, inst.source.file, inst.source.line }) else try c.format("{s}  {s}\n{s}", .{ address_text, inst.bytes, inst.text });
        const hit: Action = if (from_file) .{ .file_instruction = i } else .{ .instruction = i };
        _ = try view.listItem(&hl, r, .{ .debug_item = hit }, tooltip);
        if (current) {
            try view.coat(r, ui.alpha(colors.gold, 0.20), 4, 0.4);
            try view.icon(rect(r.x, code_y, 14, row_h), .play, 12, colors.gold);
        }
        try view.code(rect(addr_x, r.y, addr_w - 4, meta_h), address_text, addr_size, if (current) colors.gold else if (stacked) colors.muted else colors.sub);
        if (bytes_w > 14)
            try view.fittedTitle(rect(addr_x + addr_w, r.y, bytes_w - 8, meta_h), inst.bytes, 11.1, .code, colors.muted);
        if (right(r) > code_x) try instructionText(view, rect(code_x, code_y, right(r) - code_x - 3, row_h), inst.text, &palette);
    }
    try hl.paint();
    try rowThumb(view, list, self.asm_first, data.items.len, height);
}

test "unavailable source and stale lines do not change the active document or create tabs" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const a = t.allocator;
    var ws: Workspace = .{ .allocator = a, .io = t.io };
    defer ws.deinit();
    try ws.adopt(try Doc.init(a, "E:\\work\\orig.zig", "const a = 1;"));
    ws.doc().move(5, false);
    const name = "模块.cpp";
    try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = "int main() {}\n" });
    const file = try tmp.dir.realPathFileAlloc(t.io, name, a);
    defer a.free(file);
    const missing = try std.mem.concat(a, u8, &.{ file, ".missing" });
    defer a.free(missing);
    try t.expectError(error.InvalidDebugSource, activateSource(&ws, .{}));
    try t.expectError(error.FileNotFound, activateSource(&ws, .{ .file = missing, .line = 1 }));
    try t.expectError(error.InvalidDebugSource, activateSource(&ws, .{ .file = file, .line = 2 }));
    try t.expectError(error.InvalidDebugSource, activateSource(&ws, .{ .file = file, .line = 150 }));
    try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = "\x00\x01" });
    try t.expectError(error.NotUtf8Text, activateSource(&ws, .{ .file = file, .line = 1 }));
    try t.expectEqual(1, ws.tabs.items.len);
    try t.expectEqual(5, ws.doc().caret.pos);
    try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = "int main() {\n  return 0;\n}" });
    try activateSource(&ws, .{ .file = file, .line = 2 });
    try t.expectEqual(1, ws.active);
    try t.expectEqual(2, ws.tabs.items.len);
    ws.activate(0);
    try t.expectError(error.InvalidDebugSource, activateSource(&ws, .{ .file = file, .line = 4 }));
    try t.expectEqual(0, ws.active);
    try activateSource(&ws, .{ .file = file, .line = 3 });
    try t.expectEqual(2, ws.tabs.items.len);
    try t.expectEqual(1, ws.active);
}
