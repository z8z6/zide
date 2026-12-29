//! Native end-to-end regression: route real keyboard events through the
//! workbench and real clangd and Zide LSP responses back through the overlay.
const std = @import("std");
const Win = @import("win");
const App = @import("../workbench/app.zig");
const codePoint = events.codePoint;
const events = @import("input.zig");
const key = events.key;
const api = Win.api;

const scenario = @import("scenario.zig").spec(.lsp);
const base = scenario.base ++ "/project";
const header = "struct Meter {\n    int sampleCount;\n    /// 每秒的采样帧数。\n    int sampleRate;\n};\n";
const source =
    \\#include "Meter.hpp"
    \\#include <stddef.h>
    \\int framesPerSecond(const Meter &input) {
    \\    // 音频采样率
    \\    return input.sampleRate;
    \\}
    \\
    \\/// Encode one block of audio.
    \\int encode(int frames, int rate, bool stereo) {
    \\    return frames * (stereo ? 2 : 1) * rate;
    \\}
    \\
    \\int preview() {
    \\    return encode(240, 48000, true);
    \\}
    \\
;
const config =
    \\{
    \\  "audio": {
    \\    "sampleRate": 48000,
    \\    "channels": 2
    \\  },
    \\  "preview": { "name": "监听", "$ref": "#/audio/sampleRate" }
    \\}
    \\
;
const guide =
    \\# Audio guide
    \\
    \\[输出设备](routing.md#output-devices)
    \\
;
const routing =
    \\# Routing
    \\
    \\## Input devices
    \\The microphone is routed to the mixer.
    \\
    \\## Output devices
    \\Choose a device for the preview.
    \\
;
const zig_source =
    \\/// 将采样帧换算为毫秒。
    \\fn duration(frames: u32) u32 {
    \\    return frames / 48;
    \\}
    \\
    \\fn toFrames(seconds: u32, rate: u32) u32 {
    \\    return seconds * rate;
    \\}
    \\
    \\pub fn preview() u32 {
    \\    const count = toFrames(1, 48000);
    \\    return duration(count);
    \\}
    \\
;
var stage: usize = 0;
var next: f32 = 0;
var started: f32 = 0;
var diagnostics_frame: ?u64 = null;
var refreshed_file = false;
var original_clangd: ?*const @import("../lsp/session.zig") = null;
const extra_file = "zz-unopened.json";
const cpp_error = "zzz-unopened.cpp";
const note = "note: 参数类型不匹配";
const multiline = "error: no matching overload for encode(int, int, bool)\r\n" ++ note ++ "\n    encode(240, 48000, true);\n    ^~~~~~\n" ++
    "candidate: void encode(SampleRate, Channels, Encoding, Buffer, BufferLength, Instrument, Track, RecordingMode, Source, Destination, Device)";

pub fn prepare(proc: std.process.Init) !void {
    const dir = std.Io.Dir.cwd();
    try dir.createDirPath(proc.io, base);
    try dir.writeFile(proc.io, .{ .sub_path = base ++ "/Meter.hpp", .data = header });
    try dir.writeFile(proc.io, .{ .sub_path = scenario.entry.?, .data = source });
    try dir.writeFile(proc.io, .{ .sub_path = base ++ "/audio.json", .data = config });
    try dir.writeFile(proc.io, .{ .sub_path = base ++ "/guide.md", .data = guide });
    try dir.writeFile(proc.io, .{ .sub_path = base ++ "/routing.md", .data = routing });
    try dir.writeFile(proc.io, .{ .sub_path = base ++ "/audio.zig", .data = zig_source });
    try dir.writeFile(proc.io, .{ .sub_path = base ++ "/" ++ extra_file, .data = "{\n  \"invalid\": ]\n}\n" });
    try dir.writeFile(proc.io, .{ .sub_path = base ++ "/" ++ cpp_error, .data = "int broken() {\n  return missing_from_project;\n}\n" });
    try HintScroll.fixture(proc, true);
    try HintScroll.fixture(proc, false);
}

/// The first frame back on a visited line must already contain its labels,
/// even before the language server could answer a second time.
const HintScroll = struct {
    const stride = 120;
    const stops = 16;
    var step: usize = 0;
    var ticket: u64 = 0;
    var frames: usize = 0;
    var typing: ?usize = null;

    fn fixture(proc: std.process.Init, comptime zig: bool) !void {
        const a = proc.arena.allocator();
        var text: std.ArrayList(u8) = .empty;
        try text.appendSlice(a, if (zig) "fn scale(frames: u32) u32 { return frames * 2; }\n" else "int scale(int frames) { return frames * 2; }\n");
        for (0..512) |i| {
            try text.print(a, if (zig)
                "pub fn sample{d}() u32 {{\n    const value = scale(120);\n    return value;\n}}\n"
            else
                "int sample{d}() {{\n    auto value = scale(120);\n    return value;\n}}\n", .{i});
        }
        try std.Io.Dir.cwd().writeFile(proc.io, .{ .sub_path = base ++ (if (zig) "/scroll.zig" else "/scroll.cpp"), .data = text.items });
    }

    fn checkPaintedType(app: *App, row: usize) !void {
        const doc = app.layer.ws.doc();
        const visible = doc.inlay_hints.line(doc.revision, row);
        if (visible.len == 0 or visible[0].kind != .type_hint) return error.MissingVisibleType;
        const y = codePoint(app, doc.startOf(row)).y;
        for (app.desk.main.list.commands.items) |cmd| {
            if (cmd.paint != .text or @abs(cmd.bounds.y + cmd.bounds.height / 2 - y) > 1) continue;
            if (std.mem.eql(u8, cmd.paint.text.value, visible[0].text())) return;
        }
        return error.MissingPaintedType;
    }

    // Check consecutive presented frames during editing and through a
    // real server response. Check both the edited and an untouched line.
    fn exerciseTyping(app: *App, n: usize) !bool {
        const doc = app.layer.ws.doc();
        const sample = "34567";
        try checkPaintedType(app, 2);
        try checkPaintedType(app, 6);
        frames += 1;
        if (n < sample.len) {
            try events.typeText(&app.desk.main, sample[n..][0..1]);
            if (doc.inlay_hints.line(doc.revision, 2).len == 0) return error.TypeLostOnKey;
        } else if (n == sample.len) {
            if (std.mem.find(u8, doc.line(2), "scale(120" ++ sample ++ ")") == null) return error.TypingNotApplied;
            if (doc.inlay_hints.visit(doc.revision, .at(2, false)) == null) return false;
            if (ticket == app.layer.language.manager.hint_ticket) return error.MissingHintRefresh;
        } else if (n <= 2 * sample.len) {
            try app.command(.undo);
        } else {
            if (doc.dirty()) return error.ModifiedFixture;
            if (doc.inlay_hints.visit(doc.revision, .at(2, false)) == null) return false;
            std.debug.print("{s} · {d} painted samples through typing, response and undo OK\n", .{ doc.name(), frames });
            typing = null;
            frames = 0;
            return true;
        }
        typing = n + 1;
        app.desk.invalidate();
        return false;
    }

    fn exercise(app: *App) !bool {
        const doc = app.layer.ws.doc();
        const view = &app.layer.view;
        const surface = &app.desk.main;
        const manager = &app.layer.language.manager;
        const returning = step > stops;
        const top = (if (returning) 2 * stops - step else step) * stride;
        if (!doc.wrapping.valid(doc)) return false;
        if (typing) |n| return exerciseTyping(app, n);
        if (returning) {
            // Inspect a specific visible variable between wheel stops too.
            // All 512 labels have the same text, so also verify the y coordinate.
            const visual: usize = @intFromFloat(doc.scroll_y / view.line_height);
            const row = visual / 4 * 4 + 6;
            try checkPaintedType(app, row);
            frames += 1;
        }
        if (@abs(doc.scroll_y - @as(f32, @floatFromInt(top)) * view.line_height) > 1) return false;
        const labels = doc.inlay_hints.line(doc.revision, top + 2);
        if (returning and (labels.len == 0 or labels[0].kind != .type_hint)) {
            std.debug.print("Missing cached type on return to {s}:{d}\n", .{ doc.name(), top + 3 });
            return error.TypeFlickerOnScroll;
        }
        if (labels.len == 0 or labels[0].kind != .type_hint) return false;
        if (!events.drawnText(surface, labels[0].text())) {
            if (returning) return error.MissingPaintedType;
            return false;
        }
        if (step == stops) {
            for (0..512) |i| {
                const line = doc.inlay_hints.line(doc.revision, 2 + 4 * i);
                if (line.len == 0 or line[0].kind != .type_hint) return error.MissingVisitedType;
            }
            ticket = manager.hint_ticket;
            view.reduced = doc.index.lang != .zig;
        }
        if (step == 2 * stops) {
            if (manager.hint_ticket != ticket) return error.RefetchedVisitedHints;
            if (doc.dirty()) return error.ModifiedFixture;
            std.debug.print("{s} · {d} lines, 512 cached types, {d} return stops, {d} painted samples, no repeat requests OK\n", .{ doc.name(), doc.lineCount(), stops, frames });
            try shot(app, if (doc.index.lang == .zig) "lsp-return-zig" else "lsp-return-cpp");
            view.reduced = true;
            step = 0;
            frames = 0;
            doc.move(doc.endOf(2) - 2, false); // Immediately before the ')' of scale(120).
            typing = 0;
            app.desk.invalidate();
            return false;
        }
        const b = view.content();
        const delta = stride / 3 * 120;
        try events.wheel(surface, .{ .x = b.x + 50, .y = b.y + 60 }, if (step < stops) -delta else delta);
        step += 1;
        app.desk.invalidate();
        return false;
    }
};

fn openFixture(app: *App, comptime file: []const u8) !void {
    const path = try std.Io.Dir.cwd().realPathFileAlloc(app.process.io, base ++ "/" ++ file, app.allocator);
    defer app.allocator.free(path);
    try app.openFile(path);
}

fn shot(app: *App, name: []const u8) !void {
    try @import("frame_capture.zig").save(app.process.io, app.allocator, app.desk.main.renderer, name);
}

/// Check the actual editor draw list, allowing a frame between receiving a
/// response on the UI thread and the corresponding Vulkan presentation.
fn painted(app: *App, word: []const u8, role: @import("../editor/colors.zig").Role) bool {
    const surface = &app.desk.main;
    const palette = app.code_colors.palette(surface.list.theme, app.layer.ws.doc().index.lang);
    for (surface.list.commands.items) |cmd| {
        if (cmd.paint != .text) continue;
        const text = cmd.paint.text;
        if (text.face == .editor and std.mem.eql(u8, text.value, word) and std.meta.eql(text.color, palette.color(role))) return true;
    }
    return false;
}

var pointer_stage: usize = 0;
var initial_ticket: u64 = 0;
fn exercisePointer(app: *App, at: usize) !bool {
    const s = &app.desk.main;
    const doc = app.layer.ws.doc();
    const lang = &app.layer.language;
    const hover = &lang.hover;
    const field = codePoint(app, at + "sampleRate".len - 1);
    const call = codePoint(app, std.mem.findLast(u8, source, "encode").? + 1);
    if (app.overlay.mode != .none) return error.UnexpectedMouseOverlay;
    if (pointer_stage != 0 and (doc.caret.pos != 3 or !std.mem.eql(u8, doc.selection(), "#in") or
        lang.manager.ticket != initial_ticket)) return error.HoverChangedEditor;
    switch (pointer_stage) {
        0 => {
            doc.select(0, 3);
            initial_ticket = lang.manager.ticket;
            try events.move(s, call);
        },
        1 => {
            if (!try events.waitForHover(app, call)) return false;
            if (std.mem.find(u8, hover.preview.text(), "encode") == null or
                std.mem.find(u8, hover.preview.text(), "Encode one block") == null) return error.MissingFunctionDocs;
            if (!events.tooltipDrawn(s, "Encode one block")) return false;
            try shot(app, "lsp-mouse-function");
            try events.key(s, api.VK_ESCAPE, .{});
            if (hover.visible(null)) return error.EscapeDidNotHideTooltip;
            try events.move(s, field);
        },
        2 => {
            if (!try events.waitForHover(app, field)) return false;
            const value = hover.preview.text();
            if (std.mem.find(u8, value, "sampleRate") == null or std.mem.find(u8, value, "int") == null or
                std.mem.find(u8, value, "每秒的采样帧数") == null) return error.MissingFieldDocs;
            if (!events.tooltipDrawn(s, "每秒的采样帧数")) return false;
            try shot(app, "lsp-mouse-field");
            try events.keyAction(s, api.VK_CONTROL, events.ctrl, .press);
        },
        3 => {
            if (s.window.cursor != .hand) return error.MissingDefinitionCursor;
            try shot(app, "lsp-ctrl-link");
            try events.mouseLeftWith(s, field, true, events.ctrl);
            if (hover.visible(null) or lang.manager.ticket != initial_ticket) return error.PrematureDefinition;
            try events.mouseLeftWith(s, field, false, events.ctrl);
            try events.keyAction(s, api.VK_CONTROL, .{}, .release);
            if (lang.manager.ticket != initial_ticket + 1) return error.MissingPointerDefinition;
            return true;
        },
        else => unreachable,
    }
    pointer_stage += 1;
    next = app.time() + 0.15;
    app.desk.invalidate();
    return false;
}

pub fn exercise(app: *App) !void {
    const now = app.time();
    if (now < next) return;
    next = now + 0.03;
    const s = &app.desk.main;
    const ws = &app.layer.ws;
    const doc = ws.doc();
    const o = &app.overlay;
    errdefer std.debug.print("LSP window stage {d} (pointer {d}) · {s} · {s} · {s}\n", .{ stage, pointer_stage, @tagName(o.mode), o.notifications.latest() orelse "-", app.layer.language.hover.preview.text() });
    if (stage != 0 and now - started > 30) return error.LanguageWindowTimeout;
    const at = std.mem.find(u8, source, "sampleRate").?;
    const reference = std.mem.find(u8, config, "#/audio/sampleRate").?;
    const property = std.mem.find(u8, config, "sampleRate").?;
    switch (stage) {
        0 => {
            app.sound.enabled = false;
            try app.command(.theme_dark);
            try app.command(.layout_reset);
            if (app.editor_options.parameter_hints) try app.act(.{ .editor_option = .parameter_hints });
            if (app.editor_options.type_hints) try app.act(.{ .editor_option = .type_hints });
            if (!app.editor_options.ignore_case) try app.act(.{ .editor_option = .ignore_case });
            app.layer.view.reduced = true;
            if (!std.mem.eql(u8, doc.text(), source)) return error.BadFixture;
            doc.move(at + 2, false);
        },
        1 => {
            if (!doc.index.diagnostics_ready) return;
            if (pointer_stage == 0) {
                if (doc.semantic.revision != doc.revision or !painted(app, "input", .parameter)) return;
                if (!painted(app, "sampleRate", .field) or !painted(app, "<stddef.h>", .literal) or !painted(app, "\"Meter.hpp\"", .literal)) return error.BadSemanticColors;
                try shot(app, "lsp-semantic-cpp");
            }
            if (!try exercisePointer(app, at)) return;
        },
        2 => {
            if (ws.tabs.items.len != 2) return;
            if (!std.mem.eql(u8, doc.name(), "Meter.hpp") or doc.caret.pos != std.mem.find(u8, header, "sampleRate").?) return error.BadLanguageJump;
            try shot(app, "lsp-definition");
            try key(s, api.VK_LEFT, .{ .alt = true });
            if (ws.active != 0 or ws.doc().caret.pos != at + "sampleRate".len - 1) return error.WrongLanguageOrigin;
            try key(s, api.VK_RIGHT, .{ .alt = true });
            if (ws.active != 1 or ws.doc().caret.pos != std.mem.find(u8, header, "sampleRate").?) return error.WrongLanguageDestination;
            try key(s, api.VK_LEFT, .{ .alt = true });
            try key(s, 'I', events.ctrl);
        },
        3 => {
            if (o.mode != .language_info) return;
            if (std.mem.find(u8, o.info.signature(), "sampleRate") == null) return error.BadHover;
            try shot(app, "lsp-hover");
            try key(s, api.VK_ESCAPE, .{});
            try key(s, api.VK_F12, .{ .shift = true });
        },
        4 => {
            if (o.mode != .references) return;
            if (o.count < 2) return error.MissingReferences;
            try shot(app, "lsp-references");
            try key(s, api.VK_ESCAPE, .{});
            try key(s, 'T', events.ctrl);
            try events.typeText(s, "Meter");
        },
        5 => {
            if (o.mode != .search or o.scope != .symbols) return error.MissingSymbols;
            if (o.count == 0 or o.results[0] != .language_hit) return;
            if (o.count != 1) return error.DuplicateWorkspaceSymbols;
            try shot(app, "lsp-symbols");
            try key(s, api.VK_ESCAPE, .{});
            try doc.replace(.{ .start = at, .end = at + "sampleRate".len }, "sam", null);
            try key(s, api.VK_SPACE, events.ctrl);
        },
        6 => {
            if (o.mode != .completion) return;
            o.selected = for (o.choices, 0..) |choice, i| {
                if (std.mem.eql(u8, choice.insert, "sampleRate")) break i;
            } else return error.MissingCompletion;
        },
        7 => {
            try shot(app, "lsp-completion");
            const ticket = app.layer.language.manager.ticket;
            try events.typeText(s, "PLEr");
            if (o.mode != .completion or o.choices.len != 1 or ticket != app.layer.language.manager.ticket) return error.LocalFilterFailed;
            try key(s, api.VK_TAB, .{});
            if (!std.mem.eql(u8, doc.text(), source)) return error.BadCompletion;
            try app.command(.undo);
            try app.command(.problems);
        },
        8 => {
            if (!doc.index.diagnostics_ready or doc.index.issues.items.len == 0) return;
            original_clangd = (app.layer.language.manager.forDoc(ws, doc) orelse return error.MissingClangd).session;
            // Background files and other languages must not be opened just
            // because the user looks at the active document's Problems.
            for (app.layer.language.manager.slots.items) |slot| {
                if (slot.session != original_clangd) return error.UnexpectedProblemServer;
            }
            // Language.poll can publish diagnostics in this very tick. Hit
            // targets still describe the previous frame until the next paint.
            if (diagnostics_frame == null) {
                diagnostics_frame = s.renderer.stats.frames;
                if (events.findTarget(s, .{ .copy_issue = 0 }) == null)
                    std.debug.print("Diagnostics arrived before the problem rows were painted\n", .{});
            }
            if (s.renderer.stats.frames == diagnostics_frame.?) return;
            const problem_index = for (app.layer.problems.model.items, 0..) |entry, index| {
                if (entry.uid == doc.uid and std.mem.eql(u8, entry.message, doc.index.issueMessage(0))) break index;
            } else return error.NoActiveDiagnostic;
            const copy = try events.target(s, .{ .copy_issue = problem_index });
            const jump = try events.target(s, .{ .issue = problem_index });
            if (copy.x == jump.x or doc.index.issueMessage(0).len == 0) return error.MissingDiagnosticActions;
            try shot(app, "lsp-problems");
            const caret = doc.caret;
            app.put_text = events.Clipboard.write;
            defer app.put_text = Win.desktop.putText;
            try events.click(s, copy);
            try events.Clipboard.expect(doc.index.issueMessage(0));
            try events.click(s, try events.target(s, .{ .diagnostic = 0 }));
            try events.Clipboard.expect(doc.index.issueMessage(0));
            if (!std.meta.eql(caret, doc.caret)) return error.BadDiagnosticCopy;
            try events.click(s, jump);
            if (doc.rowAt(doc.caret.pos) != 4) return error.BadDiagnosticJump;
            while (doc.dirty() and doc.history.items.len > 0) {
                const rev = doc.revision;
                try app.command(.undo);
                if (doc.revision == rev) break;
            }
        },
        9 => {
            if (!doc.index.diagnostics_ready or doc.index.issues.items.len != 0) return;
            if (doc.dirty() or !std.mem.eql(u8, doc.text(), source)) return error.ModifiedSource;
            if (doc.semantic.revision != doc.revision or !painted(app, "input", .parameter)) return;
            // Move the caret before a delayed definition reply arrives.
            doc.move(at + 2, false);
            try key(s, api.VK_F12, .{});
            doc.move(0, false);
        },
        10 => {
            if (ws.active != 0 or doc.caret.pos != 0) return error.StaleDefinitionAccepted;
            try doc.replace(.{ .start = at - 1, .end = at + "sampleRate".len }, "", null);
            try events.typeText(s, ".sam");
        },
        11 => {
            if (o.mode != .completion) return;
            if (o.choices.len != 2) return error.MissingAutoCompletion;
            try key(s, api.VK_ESCAPE, .{});
            try key(s, api.VK_SPACE, events.ctrl);
            // Type before the session can paint the previous response.
            try events.typeText(s, "pleR");
        },
        12 => {
            if (o.mode != .completion) return;
            if (o.choices.len != 1 or !std.mem.eql(u8, o.choices[0].insert, "sampleRate")) return error.BadPendingCompletion;
            try key(s, api.VK_TAB, .{});
            if (!std.mem.eql(u8, doc.text(), source)) return error.BadCompletion;
            while (doc.history.items.len > 0 and doc.dirty()) {
                const rev = doc.revision;
                try app.command(.undo);
                if (doc.revision == rev) break;
            }
            if (doc.dirty() or !std.mem.eql(u8, doc.text(), source)) return error.ModifiedSource;
            try app.act(.{ .editor_option = .parameter_hints });
            try app.command(.theme_light);
        },
        13 => {
            const start = std.mem.find(u8, source, "240, 48000, true").?;
            const labels = doc.inlay_hints.line(doc.revision, doc.rowAt(start));
            if (labels.len == 0) return;
            if (labels.len != 3) return error.WrongLabelCount;
            for (labels, [_][]const u8{ "frames:", "rate:", "stereo:" }) |*hint, name| {
                if (!std.mem.eql(u8, hint.text(), name)) return error.WrongParameter;
            }
            doc.select(start, start + "240, 48000, true".len);
            if (!std.mem.eql(u8, doc.selection(), "240, 48000, true")) return error.LabelInSelection;
            doc.move(start, false);
        },
        14 => {
            try shot(app, "lsp-parameters-light");
            try app.act(.{ .editor_option = .parameter_hints });
            if (doc.inlay_hints.items.items.len != 0) return error.VisibleAfterDisable;
        },
        15 => {
            for (s.list.commands.items) |cmd| {
                if (cmd.paint == .text and std.mem.eql(u8, cmd.paint.text.value, "frames:")) return error.StaleHint;
            }
            if (doc.dirty() or !std.mem.eql(u8, doc.text(), source)) return error.ModifiedSource;
            try app.command(.theme_dark);
            try openFixture(app, "audio.json");
        },
        16 => {
            if (!doc.index.diagnostics_ready) return;
            if (doc.index.lang != .json or doc.index.issues.items.len != 0) return error.BadJsonFixture;
            // Chinese text before the reference exercises byte / UTF-16 conversion.
            const p = codePoint(app, reference + "#/audio/sam".len);
            try events.mouseLeftWith(s, p, true, events.ctrl);
            try events.mouseLeftWith(s, p, false, events.ctrl);
        },
        17 => {
            if (doc.caret.pos != property) return;
            try shot(app, "lsp-json-definition");
            try key(s, api.VK_LEFT, .{ .alt = true });
            if (doc.caret.pos != reference + "#/audio/sam".len) return error.WrongJsonOrigin;
            try key(s, api.VK_RIGHT, .{ .alt = true });
            if (doc.caret.pos != property) return error.WrongJsonDestination;
            try doc.replace(.{ .start = reference + "#/audio/sam".len, .end = reference + "#/audio/sampleRate".len }, "", null);
            try key(s, api.VK_SPACE, events.ctrl);
        },
        18 => {
            if (o.mode != .completion) return;
            o.selected = for (o.choices, 0..) |choice, i| {
                if (std.mem.eql(u8, choice.insert, "#/audio/sampleRate")) break i;
            } else return error.MissingJsonPointerCompletion;
            try shot(app, "lsp-json-completion");
            try key(s, api.VK_TAB, .{});
            if (!std.mem.eql(u8, doc.text(), config)) return error.BadJsonPointerInsertion;
            const number = std.mem.find(u8, config, "48000").?;
            try doc.replace(.{ .start = number, .end = number + 5 }, "?", null);
        },
        19 => {
            if (!doc.index.diagnostics_ready or doc.index.issues.items.len == 0) return;
            if (doc.index.issues.items[0].row != 2) return error.BadJsonDiagnostic;
            try shot(app, "lsp-json-problems");
            while (doc.dirty() and doc.history.items.len > 0) {
                const rev = doc.revision;
                try app.command(.undo);
                if (doc.revision == rev) break;
            }
        },
        20 => {
            if (!doc.index.diagnostics_ready or doc.index.issues.items.len != 0) return;
            if (doc.dirty() or !std.mem.eql(u8, doc.text(), config)) return error.ModifiedJsonFixture;
            try openFixture(app, "guide.md");
        },
        21 => {
            if (!doc.index.diagnostics_ready) return;
            if (doc.index.lang != .markdown or doc.index.issues.items.len != 0) return error.BadMarkdownFixture;
            doc.move(std.mem.find(u8, guide, "output-devices").? + 2, false);
            try key(s, api.VK_F12, .{});
        },
        22 => {
            if (!std.mem.eql(u8, doc.name(), "routing.md") or !doc.index.diagnostics_ready) return;
            if (doc.caret.pos != std.mem.find(u8, routing, "Output devices").? or doc.index.folds.at(5) == null) return error.BadMarkdownJump;
            try shot(app, "lsp-markdown-definition");
            try key(s, api.VK_LEFT, .{ .alt = true });
            if (!std.mem.eql(u8, ws.doc().name(), "guide.md") or ws.doc().caret.pos != std.mem.find(u8, guide, "output-devices").? + 2) return error.WrongMarkdownOrigin;
            try key(s, api.VK_RIGHT, .{ .alt = true });
            if (!std.mem.eql(u8, ws.doc().name(), "routing.md") or ws.doc().caret.pos != std.mem.find(u8, routing, "Output devices").?) return error.WrongMarkdownDestination;
            try app.command(.theme_light);
            try app.act(.{ .editor_option = .type_hints });
            try openFixture(app, "audio.zig");
        },
        23 => {
            if (!std.mem.eql(u8, doc.text(), zig_source)) return error.BadZigFixture;
            if (!doc.index.diagnostics_ready) return;
            if (doc.semantic.revision != doc.revision or !painted(app, "seconds", .parameter)) return;
            const index = std.mem.find(u8, zig_source, "count =").?;
            const row = doc.rowAt(index);
            const hints = doc.inlay_hints.line(doc.revision, row);
            if (hints.len == 0) return;
            if (hints.len != 1 or hints[0].kind != .type_hint or !std.mem.eql(u8, hints[0].text(), ": u32") or
                hints[0].byte != index + "count".len - doc.startOf(row)) return error.BadInferredType;
            for (s.list.commands.items) |cmd| {
                if (cmd.paint == .text and std.mem.eql(u8, cmd.paint.text.value, ": u32")) break;
            } else return;
            try shot(app, "lsp-inferred-types");
            doc.select(index, index + "count = toFrames(1, 48000);".len);
            if (!std.mem.eql(u8, doc.selection(), "count = toFrames(1, 48000);")) return error.TypeInSelection;
            doc.move(index, false);
            try events.move(s, codePoint(app, std.mem.findLast(u8, zig_source, "count").? + 4));
        },
        24 => {
            const hover = &app.layer.language.hover;
            if (!try events.waitForHover(app, codePoint(app, std.mem.findLast(u8, zig_source, "count").? + 4))) return;
            if (std.mem.find(u8, hover.preview.text(), "u32") == null or o.mode != .none) return error.MissingVariableType;
            if (!events.tooltipDrawn(s, "u32")) return;
            try shot(app, "lsp-mouse-zig-variable");
            try events.move(s, codePoint(app, std.mem.findLast(u8, zig_source, "duration").? + 2));
        },
        25 => {
            const hover = &app.layer.language.hover;
            if (!try events.waitForHover(app, codePoint(app, std.mem.findLast(u8, zig_source, "duration").? + 2))) return;
            if (std.mem.find(u8, hover.preview.text(), "duration") == null or
                std.mem.find(u8, hover.preview.text(), "采样帧") == null or o.mode != .none) return error.MissingZigDocs;
            if (!events.tooltipDrawn(s, "采样帧")) return;
            try shot(app, "lsp-mouse-zig-function");
            const call = codePoint(app, std.mem.findLast(u8, zig_source, "duration").? + 7);
            const end = codePoint(app, std.mem.findLast(u8, zig_source, "count").? + 4);
            const ticket = app.layer.language.manager.ticket;
            try events.mouseLeftWith(s, call, true, events.ctrl);
            try events.move(s, end);
            try events.mouseLeftWith(s, end, false, events.ctrl);
            if (app.layer.language.manager.ticket != ticket or doc.selection().len == 0 or hover.visible(null)) return error.CtrlDragJumped;
            try events.mouseLeftWith(s, call, true, events.ctrl);
            try events.mouseLeftWith(s, call, false, events.ctrl);
        },
        26 => {
            if (doc.caret.pos != std.mem.find(u8, zig_source, "duration").?) return;
            if (doc.dirty() or !std.mem.eql(u8, doc.text(), zig_source)) return error.ModifiedZigFixture;
            try app.act(.{ .editor_option = .parameter_hints });
            try app.command(.theme_dark);
        },
        27 => {
            const row = doc.rowAt(std.mem.find(u8, zig_source, "count =").?);
            const hints = doc.inlay_hints.line(doc.revision, row);
            if (hints.len < 2) return;
            if (hints[0].kind != .type_hint or hints[1].kind != .parameter) return error.BadCombinedHints;
            for (s.list.commands.items) |cmd| {
                if (cmd.paint == .text and std.mem.eql(u8, cmd.paint.text.value, "seconds:")) break;
            } else return;
            try shot(app, "lsp-combined-hints");
            try app.act(.{ .editor_option = .type_hints });
        },
        28 => {
            const row = doc.rowAt(std.mem.find(u8, zig_source, "count =").?);
            const hints = doc.inlay_hints.line(doc.revision, row);
            if (hints.len == 0) return;
            if (hints.len != 2 or hints[0].kind != .parameter or hints[1].kind != .parameter) return error.VisibleTypeAfterDisable;
            try app.act(.{ .editor_option = .parameter_hints });
            if (doc.dirty() or !std.mem.eql(u8, doc.text(), zig_source)) return error.ModifiedZigFixture;
            for (ws.tabs.items) |*tab| if (tab.dirty()) return error.ModifiedFixture;
            while (ws.tabs.items.len > 1) try app.act(.{ .close = ws.tabs.items.len - 1 });
            try app.command(.close_tab);
        },
        29 => {
            if (!doc.start_page or doc.dirty() or ws.tabs.items.len != 1) return error.MissingStartPage;
            var shortcut_count: u8 = 0;
            for (s.list.commands.items) |cmd| {
                if (cmd.paint == .text and std.mem.eql(u8, cmd.paint.text.value, "UTF-8")) return error.StartPageShowingFileProperties;
                if (cmd.paint == .text and std.mem.eql(u8, cmd.paint.text.value, "Ctrl")) shortcut_count += 1;
            }
            if (shortcut_count < 2 or !events.drawnText(s, "Shift")) return error.MissingStartPageKeys;
            try shot(app, "editor-welcome");
            const pos = try events.target(s, .start_page);
            const before = ws.counter;
            try events.click(s, pos);
            try events.typeText(s, "ignored");
            try app.command(.save);
            try app.command(.duplicate_line);
            if (!doc.start_page or doc.text().len != 0 or doc.dirty() or ws.counter != before) return error.EditedStartPage;
            try events.click(s, pos);
            if (ws.tabs.items.len != 1 or !ws.doc().untitled or ws.doc().start_page or ws.counter != before + 1) return error.ScratchNotCreated;
        },
        30 => {
            if (!std.mem.endsWith(u8, doc.name(), ".md") or doc.index.lang != .markdown or doc.dirty()) return error.ExpectedMarkdownDraft;
            try events.typeText(s, "temporary");
            if (!doc.dirty() or !std.mem.eql(u8, doc.text(), "temporary")) return error.ScratchNotFocused;
            while (doc.dirty()) {
                const revision = doc.revision;
                try app.command(.undo);
                if (revision == doc.revision) return error.ScratchUndoFailed;
            }
            try app.command(.close_tab);
        },
        31 => {
            if (!doc.start_page) return error.MissingStartPage;
            try app.command(.new_file);
            if (ws.tabs.items.len != 1 or !ws.doc().untitled or ws.doc().start_page or ws.doc().dirty()) return error.ScratchNotCreated;
        },
        32 => {
            if (!std.mem.endsWith(u8, doc.name(), ".zig") or doc.index.lang != .zig) return error.ExpectedZigDraft;
            try doc.insert("Render render RENDER");
            doc.move(0, false);
            try app.command(.find);
            try events.typeText(s, "render");
            if (o.matches != 3 or !std.mem.eql(u8, doc.selection(), "Render")) return error.BadFoldedSearch;
            try app.command(.find_prev);
            if (!std.mem.eql(u8, doc.selection(), "RENDER")) return error.BadReverseSearch;
            try app.act(.{ .editor_option = .ignore_case });
            if (o.matches != 1 or !std.mem.eql(u8, doc.selection(), "render")) return error.BadExactSearch;
            try app.command(.find_next);
            if (!std.mem.eql(u8, doc.selection(), "render")) return error.BadExactWrap;
            try app.act(.{ .editor_option = .ignore_case });
            if (o.matches != 3) return error.StaleFindCount;
            try app.command(.dismiss);
            try app.command(.undo);
            if (doc.dirty()) return error.StaleDraft;
            try app.command(.close_tab);
            try app.command(.theme_light);
            app.setLanguage(.en);
        },
        33 => {
            if (!doc.start_page or !std.mem.eql(u8, doc.name(), "Start")) return error.UntranslatedStartPage;
            if (!events.drawnText(s, "Ctrl") or !events.drawnText(s, "Shift")) return error.MissingStartPageKeys;
            for (app.layer.language.manager.slots.items) |slot| {
                if (slot.session == original_clangd and slot.state == .ready) break;
            } else return error.EditorServerStoppedOnLastTab;
            try shot(app, "editor-welcome-light");
            app.setLanguage(.zh);
            try app.command(.theme_dark);
            try openFixture(app, "audio.cpp");
            if (ws.tabs.items.len != 1 or ws.doc().untitled or ws.doc().start_page or !std.mem.eql(u8, ws.doc().text(), source)) return error.PlaceholderRetained;
            try app.act(.{ .editor_option = .type_hints });
            if (app.editor_options.wrap == .off) try app.command(.word_wrap);
            try openFixture(app, "scroll.zig");
        },
        34 => {
            if (!try HintScroll.exercise(app)) return;
            try app.act(.{ .editor_option = .parameter_hints });
            try app.command(.word_wrap);
            try openFixture(app, "scroll.cpp");
        },
        35 => {
            if (!try HintScroll.exercise(app)) return;
            try openFixture(app, "audio.cpp");
            try app.command(.problems);
        },
        36 => {
            if (!doc.index.diagnostics_ready) return;
            for (app.layer.problems.model.items) |item| {
                if (!ws.folders.equal(item.path, doc.path)) return error.UnexpectedBackgroundProblem;
            }
            doc.index.clearIssues();
            try doc.index.addIssue(.{ .row = 4, .col = 17, .width = 10 }, multiline);
            app.put_text = events.Clipboard.write;
        },
        37 => {
            if (!events.drawnText(s, note) or !events.drawnText(s, "    ^~~~~~")) return error.MissingMultilineText;
            const p = try events.target(s, .{ .diagnostic = 0 });
            if (!std.mem.eql(u8, s.controls.hit(p).?.tip, multiline)) return error.TruncatedDiagnostic;
            try events.move(s, p);
        },
        38 => {
            const p = try events.target(s, .{ .diagnostic = 0 });
            var notes: usize = 0;
            for (s.list.commands.items) |cmd| {
                if (cmd.paint == .text and std.mem.eql(u8, cmd.paint.text.value, note)) notes += 1;
            }
            if (notes < 2) {
                if (!s.controls.hit(p).?.bounds.contains(s.controls.pointer)) try events.move(s, p);
                app.desk.invalidate();
                return;
            }
            try shot(app, "lsp-file-problems");
            const model = &app.layer.problems.model;
            const row = for (model.items, 0..) |item, i| {
                if (item.uid == doc.uid) break i;
            } else return error.MissingMultilineText;
            try events.click(s, try events.target(s, .{ .copy_issue = row }));
            try events.Clipboard.expect(multiline);
            if (model.items.len != 1) return error.UnexpectedBackgroundProblem;
            try events.click(s, try events.target(s, .{ .issue = row }));
            try events.Clipboard.expectNoWrite();
            if (doc.location().row != 4 or doc.location().col != 17) return error.WrongDiagnosticTarget;
            try openFixture(app, extra_file);
            if (model.at(ws.doc(), row) != null) return error.StaleProblemAction;
        },
        39 => {
            if (!doc.index.diagnostics_ready) return;
            const model = &app.layer.problems.model;
            if (!model.current(doc)) return;
            if (model.items.len == 0) return error.MissingCurrentFileDiagnostic;
            for (model.items) |item| {
                if (item.uid != doc.uid or !ws.folders.equal(item.path, doc.path)) return error.StaleProblemAfterSwitch;
            }
            if (!refreshed_file) {
                try events.click(s, try events.target(s, .refresh_problems));
                refreshed_file = true;
                return;
            }
            const expected = model.items[0].row;
            try events.click(s, try events.target(s, .{ .issue = 0 }));
            if (doc.location().row != expected) return error.WrongDiagnosticTarget;
            try events.rightClick(s, try events.tab(s, .doc(ws.active)));
        },
        40 => {
            try events.click(s, try events.menuItem(app, s, .copy_path));
            try events.Clipboard.expect(doc.path);
            try app.command(.reveal_file);
        },
        41 => {
            const index = ws.findEntry(doc.path) orelse return error.MissingBrowserPath;
            try events.rightClick(s, try events.target(s, .{ .browser = .{ .select = index } }));
        },
        42 => {
            try events.click(s, try events.menuItem(app, s, .copy_browser_path));
            try events.Clipboard.expect(ws.entries()[ws.findEntry(doc.path).?].path);
        },
        43 => {
            try events.rightClick(s, try events.target(s, .{ .browser = .{ .folder = null } }));
        },
        44 => {
            try events.click(s, try events.menuItem(app, s, .copy_browser_path));
            try events.Clipboard.expect(ws.folders.paths[0]);
            app.put_text = Win.desktop.putText;
            std.debug.print("Multiline diagnostics, current-file isolation and tab switching, file and folder clipboard actions OK\n", .{});
            std.debug.print("native language navigation, hover, Ctrl+click, completion, parameter and type hints, diagnostics, stale results, JSON pointers, Markdown anchors and empty editor OK\n", .{});
            return app.command(.quit);
        },
        else => unreachable,
    }
    std.debug.print("LSP window stage {d} OK\n", .{stage});
    stage += 1;
    started = now;
    next = now + 0.24;
    app.desk.startAnimation(now, 0.4);
    app.desk.invalidate();
}
