//! Real workbench input, no external process attachment or injected UI state.
const std = @import("std");
const App = @import("../workbench/app.zig");
const ui = @import("../workbench/interface.zig");
const events = @import("input.zig");
const Session = @import("../debugger/session.zig");
const api = @import("win").api;
const capture = @import("frame_capture.zig");
var stage: usize = 0;
var started: f32 = 0;
var next: f32 = 0;
var source_line: usize = 0;
var pc: u64 = 0;
var caller_pos: usize = 0;
var source_tab: usize = 0;
var caller_depth: usize = 0;

fn click(s: *App.Surface, action: ui.Action) !void {
    try events.click(s, try events.target(s, action));
}
fn shot(app: *App, name: []const u8) !void {
    try capture.save(app.process.io, app.allocator, app.desk.main.renderer, name);
}
fn stopped(session: *Session) bool {
    return session.state == .paused and session.frame() != null and session.disassembly.current != null and session.pending.items.len == 0;
}
fn hasInline(app: *App, label: []const u8, value: []const u8) bool {
    const area = app.layer.view.content();
    var label_y: ?f32 = null;
    for (app.desk.main.list.commands.items) |cmd| {
        if (cmd.paint != .text or cmd.bounds.intersect(area).empty()) continue;
        const text = cmd.paint.text.value;
        if (label_y == cmd.bounds.y and std.mem.eql(u8, text, value)) return true;
        label_y = if (std.mem.eql(u8, text, label)) cmd.bounds.y else null;
    }
    return false;
}
pub fn exercise(app: *App) !void {
    const now = app.time();
    if (now < next) return;
    next = now + 0.03;
    const s = &app.desk.main;
    const layer = app.layer;
    const doc = layer.ws.doc();
    const session = &layer.debug_session;
    const panel = &layer.debug_panel;
    errdefer {
        std.debug.print("debug window stage {d} · {s} · {s} · {s}\n", .{ stage, @tagName(session.state), session.reason, app.overlay.notifications.latest() orelse "-" });
        for (0..session.console.len) |i| std.debug.print("{s}\n", .{session.console.at(i).text});
    }
    if (stage > 0 and now - started > 28) return error.NativeDebuggerTimeout;
    if (session.state == .failed) return error.DebugAdapterFailed;
    // Debugging must leave the source alone. Fail at the first unexpected
    // edit instead of reaching a save dialog on the final close event.
    for (layer.ws.tabs.items) |*tab| if (tab.dirty()) return error.DebugSourceEdited;
    switch (stage) {
        0 => {
            app.sound.enabled = false;
            app.setLanguage(.zh);
            app.setRenderStyle(.matte);
            app.theme = .dark;
            const program = app.process.environ_map.get("ZIDE_DEBUG_PROGRAM") orelse return error.MissingProgram;
            if (layer.builds.busy() != null or layer.builds.book() == null) return;
            try @import("../workbench/debug/panel.zig").importProgram(app, .{
                .name = "Mixer LLDB",
                .program = program,
                .cwd = layer.workingDirectory(),
                .arguments = "\"native check\"",
                .environment = "ZIDE_LLDB_CHECK=passed",
            });
            const mark = std.mem.find(u8, doc.text(), "const left =") orelse return error.InvalidFixture;
            source_line = doc.rowAt(mark) + 1;
            doc.move(mark, false);
            if (layer.frame.status.position(.debugger) != .none) return error.UnexpectedDebugButton;
            try app.command(.debugger);
        },
        1 => {
            if (!layer.frame.dock.isActive(.debugger)) return error.MissingDebugger;
            try click(s, .{ .breakpoint = source_line - 1 });
            if (session.breakpoints.items.len != 1 or doc.bookmarks.items.len != 0) return error.GutterConflict;
            try events.key(s, api.VK_F8, events.ctrl);
            if (session.breakpoints.items.len != 0) return error.BreakpointShortcut;
            try events.key(s, api.VK_F8, events.ctrl);
            try click(s, .{ .debug_item = .{ .page = .breakpoints } });
        },
        2 => {
            if (panel.page != .breakpoints or session.breakpoints.items.len != 1) return error.BreakpointPage;
            _ = try events.target(s, .{ .debug_item = .{ .remove = 0 } });
            try shot(app, "debug-breakpoints");
            try click(s, .cmd(.disassembly));
        },
        3 => {
            if (!layer.frame.dock.isActive(.disassembly)) return error.MissingDisassembly;
            try events.key(s, api.VK_F5, .{});
        },
        4 => {
            if (!stopped(session)) return;
            if (session.frame().?.source.line != source_line or doc.location().row + 1 != source_line) return error.WrongSource;
            if (!session.breakpoints.items[0].verified or session.frames.len < 2 or session.scopes.len == 0) return error.BadBreakpointStop;
            pc = session.frame().?.pc orelse return error.MissingPC;
            if (pc != session.disassembly.items[session.disassembly.current.?].pc) return error.WrongInstruction;
        },
        5 => {
            try shot(app, "debugger");
            if (!hasInline(app, "scaled = ", "21") or !hasInline(app, "self.pan = ", "2")) return error.MissingInlineValues;
            _ = try events.target(s, .{ .debug_item = .{ .instruction = session.disassembly.current.? } });
            // Optional offline decoder can inspect the same file without
            // replacing LLDB's selected stack frame or changing execution.
            if (std.Io.Dir.cwd().access(app.process.io, "tools/lsp/llvm-disasm/bin/LLVM-C.dll", .{})) {
                source_tab = layer.ws.active;
                const program = app.process.environ_map.get("ZIDE_DEBUG_PROGRAM") orelse return error.MissingProgram;
                try app.openFile(program);
                const bin = &(layer.ws.doc().binary orelse return error.MissingPE);
                const entry = bin.info.entryOffset() orelse return error.MissingEntry;
                try app.act(.{ .binary = .{ .code = entry } });
            } else |err| {
                if (err != error.FileNotFound) return err;
                stage = 7;
            }
        },
        6 => {
            if (panel.offline.error_state) |err| return err;
            if (!panel.showing_file or panel.offline.instructionSpan() == null or !stopped(session)) return error.MissingFileAssembly;
            if (session.frame().?.pc != pc or session.disassembly.items[session.disassembly.current.?].pc != pc) return error.FileChangedDebugger;
            try shot(app, "debugger-file");
            try click(s, .{ .debug_item = .toggle_source });
        },
        7 => {
            if (panel.showing_file or !stopped(session) or session.frame().?.pc != pc) return error.MissingDebugAssembly;
            _ = try events.target(s, .{ .debug_item = .{ .instruction = session.disassembly.current.? } });
            try shot(app, "debugger-live");
            app.selectItem(.doc(source_tab));
            std.debug.print("File and live assembly round trip kept the LLDB frame and execution point OK\n", .{});
        },
        8 => {
            if (doc.binary != null or doc.location().row + 1 != source_line) return error.DidNotRestoreSource;
            try click(s, .{ .debug_item = .{ .frame = 1 } });
        },
        9 => {
            if (!stopped(session)) return;
            if (session.selected != 1 or session.frame().?.pc == pc) return error.SameFrame;
            if (doc.location().row + 1 != session.frame().?.source.line) return error.CallerSource;
            if (!hasInline(app, "sample = ", "7")) return;
            if (hasInline(app, "scaled = ", "21")) return error.StaleCallee;
            try shot(app, "debugger-caller");
            try click(s, .{ .debug_item = .{ .frame = 0 } });
        },
        10 => {
            if (!stopped(session) or session.frame().?.pc != pc) return;
            if (panel.no_source or doc.location().row + 1 != source_line) return error.SourceNotRestored;
            if (layer.views.active().jumps.steps.items.len != 0) return error.AutomaticCodeJump;
            try click(s, .{ .debug_item = .{ .page = .registers } });
        },
        11 => {
            if (!stopped(session)) return;
            for (session.scopes) |scope| {
                if (scope.registers and scope.children != null and scope.children.?.len > 0) break;
            } else return error.NoRegisterGroup;
            try shot(app, "debug-registers");
            try click(s, .cmd(.debug_over_instruction));
        },
        12 => {
            if (!stopped(session)) return;
            if (pc == session.frame().?.pc) return error.StaleInstruction;
            try events.key(s, api.VK_F8, .{});
        },
        13 => {
            if (!stopped(session)) return;
            if (session.frame().?.source.line == source_line) return error.StaleSource;
            try app.command(.theme_light);
            try click(s, .{ .debug_item = .{ .page = .variables } });
        },
        14 => {
            try shot(app, "debugger-light");
            if (!hasInline(app, "scaled = ", "21") or !hasInline(app, "self.pan = ", "2")) return error.MissingStepValues;
            try click(s, .cmd(.debug_start));
        },
        15 => {
            if (session.adapter != null) return;
            if (session.exit_code != 0 or panel.page != .console) return error.BadDebugExit;
        },
        16 => {
            if (hasInline(app, "scaled = ", "21") or panel.inline_values.len != 0) return error.StaleDebugValues;
            try shot(app, "debug-console");
            try events.key(s, api.VK_F5, .{ .control = true, .shift = true });
        },
        17 => {
            if (!stopped(session)) return;
            caller_pos = doc.caret.pos;
            try app.act(.{ .dock = .{ .close = .disassembly } });
            try events.key(s, api.VK_F5, .{});
        },
        18 => {
            if (layer.frame.dock.visible(.disassembly)) return error.DisassemblyStillOpen;
            if (session.state != .running) return error.NotRunning;
            if (hasInline(app, "scaled = ", "21")) return error.StaleRunningValue;
            // Pause the fixture during Sleep. The Windows wait routine has
            // a real instruction pointer and no available project source.
            try app.command(.debug_pause);
        },
        19 => {
            if (!stopped(session) or panel.center_pc) return;
            if (!panel.no_source or !layer.frame.dock.isActive(.disassembly)) return error.NoAutomaticDisassembly;
            if (doc.caret.pos != caller_pos) return error.MovedWithoutSource;
            const current = session.disassembly.current.?;
            if (session.frame().?.pc != session.disassembly.items[current].pc) return error.WrongExternalPC;
            _ = try events.target(s, .{ .debug_item = .{ .instruction = current } });
            try shot(app, "debugger-no-source");
            try app.command(.debug_restart);
        },
        20 => {
            if (!stopped(session)) return;
            if (panel.no_source or !Session.model.samePath(session.frame().?.source.file, doc.path) or
                doc.location().row + 1 != source_line) return error.SourceNotRestored;
            if (layer.views.active().jumps.steps.items.len != 0) return error.AutomaticCodeJump;
            // Break immediately before a noinline call, then exercise both
            // step-in and step-out through the real keyboard dispatch.
            const call = std.mem.find(u8, doc.text(), "const peak = track.level") orelse return error.InvalidFixture;
            try session.toggle(doc.path, source_line);
            source_line = doc.rowAt(call) + 1;
            try session.toggle(doc.path, source_line);
            try events.key(s, api.VK_F5, .{ .control = true, .shift = true });
        },
        21 => {
            if (!stopped(session)) return;
            if (session.frame().?.source.line != source_line) return error.WrongCaller;
            caller_depth = session.frames.len;
            try events.key(s, api.VK_F7, .{});
        },
        22 => {
            if (!stopped(session)) return;
            if (session.frames.len <= caller_depth or std.mem.find(u8, session.frame().?.name, "level") == null) return error.DidNotStepInto;
            try events.key(s, api.VK_F8, .{ .shift = true });
        },
        23 => {
            if (!stopped(session)) return;
            if (session.frames.len != caller_depth or std.mem.find(u8, session.frame().?.name, "mix") == null) return error.DidNotStepOut;
            try click(s, .cmd(.debug_stop));
        },
        24 => {
            if (session.adapter != null) return;
            if (session.frame() != null or session.disassembly.current != null) return error.StaleDebugFrame;
            std.debug.print("LLDB source, inline values, automatic assembly fallback, F8, F7, Shift+F8, exit, restart and stop OK\n", .{});
            return app.command(.quit);
        },
        else => unreachable,
    }
    std.debug.print("Debugger stage {d} OK\n", .{stage});
    stage += 1;
    started = now;
    next = now + 0.24;
    app.desk.startAnimation(now, 0.4);
    app.desk.invalidate();
}
