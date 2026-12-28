//! Native Win32/Vulkan checks. Only the private test workspace is written.
const std = @import("std");
const App = @import("../workbench/app.zig");
const ui = @import("../workbench/interface.zig");
const events = @import("input.zig");
const api = @import("win").api;
const alt = events.Keys{ .alt = true };
const capture = @import("frame_capture.zig");
const scenario = @import("scenario.zig").spec(.visualization);
const project = scenario.base ++ "/project";
const config = scenario.state ++ "/config";
const voice_header =
    \\#pragma once
    \\
    \\class Voice {
    \\public:
    \\    virtual void stop() = 0;
    \\    int gain(int sample) const;
    \\    float gain(float sample) const;
    \\};
    \\
    \\template <typename T>
    \\struct Channel { T sample; };
    \\
    \\template <>
    \\struct Channel<float> { float left, right; };
    \\
    \\class Synth : public Voice {
    \\public:
    \\    void stop() override {}
    \\};
    \\
    \\class Spectrum;
;
const voice_source = "#include \"voice.hpp\"\n" ++ @as([44]u8, @splat('\n')) ++
    \\// Clamping avoids overflow in the integer path.
    \\int Voice::gain(int value) const {
    \\    return value < 0 ? 0 : value;
    \\}
    \\
    \\float Voice::gain(float value) const {
    \\    return value * 0.5f;
    \\}
    \\
    \\struct Bass final : public Voice {
    \\    void stop() override {}
    \\};
    \\
    \\class Spectrum {};
    \\
++ @as([45]u8, @splat('\n'));
const bridge =
    \\const audio = @cImport({
    \\    @cInclude("gain.h");
    \\});
    \\extern fn audio_reset() void;
    \\
    \\pub fn play(sample: i32) i32 {
    \\    audio_reset();
    \\    return audio.apply_gain(sample, 2);
    \\}
;
const implementation = "#include \"gain.h\"\n" ++ @as([44]u8, @splat('\n')) ++
    \\static int current_gain = 1;
    \\static int peak = 0;
    \\
    \\void audio_reset(void) {
    \\    current_gain = 1;
    \\    peak = 0;
    \\}
    \\
    \\// Apply the gain before sending a sample to the output.
    \\int apply_gain(int sample, int gain) {
    \\    current_gain = gain;
    \\    int output = sample * current_gain;
    \\    if (output > peak) peak = output;
    \\    return output;
    \\}
    \\
    \\int audio_peak(void) {
    \\    return peak;
    \\}
++ @as([54]u8, @splat('\n'));
const llvm =
    \\; Normalize a signed sample before mixing.
    \\define i32 @normalize(i32 %level) {
    \\entry:
    \\  %neg = icmp slt i32 %level, 0
    \\  br i1 %neg, label %invert, label %keep
    \\
    \\invert:
    \\  %abs = sub i32 0, %level
    \\  br label %mix
    \\
    \\keep:
    \\  br label %mix
    \\
    \\mix:
    \\  %sample = phi i32 [ %abs, %invert ], [ %level, %keep ]
    \\  ret i32 %sample
    \\}
    \\
    \\define void @repeat(i1 %next) {
    \\  br label %loop
    \\loop:
    \\  br i1 %next, label %loop, label %end
    \\end:
    \\  ret void
    \\}
;
const mlir =
    \\module {
    \\  func.func @accumulate(%n: i32) -> i32 {
    \\    %c0 = arith.constant 0 : i32
    \\    cf.br ^header(%c0 : i32)
    \\  ^header(%i: i32):
    \\    %ok = arith.cmpi slt, %i, %n : i32
    \\    cf.cond_br %ok, ^step, ^exit
    \\  ^step:
    \\    %c1 = arith.constant 1 : i32
    \\    %next = arith.addi %i, %c1 : i32
    \\    cf.br ^header(%next : i32)
    \\  ^exit:
    \\    return %i : i32
    \\  }
    \\}
;
const mir =
    \\---
    \\name: filter
    \\body: |
    \\  bb.0.entry:
    \\    successors: %bb.1(0x60000000), %bb.2(0x20000000)
    \\    $eax = COPY $edi
    \\    JCC_1 %bb.2, 4, implicit $eflags
    \\
    \\  bb.1.process:
    \\    $eax = ADD32ri8 $eax, 1, implicit-def $eflags
    \\    JMP_1 %bb.3
    \\
    \\  bb.2.bypass:
    \\    $eax = MOV32ri 0
    \\
    \\  bb.3.exit:
    \\    RET64 $eax
    \\...
;
var stage: usize = 0;
var next: f32 = 0;
var started: f32 = 0;
var workspace: []const u8 = "";

pub fn prepare(init: std.process.Init) !void {
    try @import("bindings.zig").verify(init);
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(init.io, project);
    try cwd.createDirPath(init.io, config);
    try cwd.writeFile(init.io, .{ .sub_path = config ++ "/preferences.json", .data = "{}" });
    try cwd.writeFile(init.io, .{ .sub_path = scenario.entry.?, .data = llvm });
    try cwd.writeFile(init.io, .{ .sub_path = project ++ "/accumulate.mlir", .data = mlir });
    try cwd.writeFile(init.io, .{ .sub_path = project ++ "/filter.mir", .data = mir });
    try cwd.writeFile(init.io, .{ .sub_path = project ++ "/mixer.zig", .data = "const std = @import(\"std\");\nconst fx = @import(\"filter.zig\");\n" });
    try cwd.writeFile(init.io, .{ .sub_path = project ++ "/filter.zig", .data = "pub const rate = 48000;\n" });
    try cwd.writeFile(init.io, .{ .sub_path = project ++ "/node.hpp", .data = "#pragma once\nclass AudioNode {};\nstruct Meter { virtual void reset() = 0; };\n" });
    try cwd.writeFile(init.io, .{ .sub_path = project ++ "/effect.hpp", .data =
        \\#pragma once
        \\#include "node.hpp"
        \\
        \\class Effect : public AudioNode, public Meter {
        \\public:
        \\    void reset() override {}
        \\};
        \\
        \\class Delay final : public Effect {};
    });
    try cwd.writeFile(init.io, .{ .sub_path = project ++ "/reverb.cpp", .data = "#include \"effect.hpp\"\nclass Reverb : public Effect {};\n" });
    try cwd.writeFile(init.io, .{ .sub_path = project ++ "/Engine.java", .data = "class Engine extends Processor implements Audible {}\n" });
    try cwd.writeFile(init.io, .{ .sub_path = project ++ "/Processor.java", .data = "class Processor {}\ninterface Audible {}\nclass Synth extends Engine {}\n" });
    try cwd.writeFile(init.io, .{ .sub_path = project ++ "/bridge.zig", .data = bridge });
    try cwd.writeFile(init.io, .{ .sub_path = project ++ "/gain.h", .data = "int apply_gain(int sample, int gain);\nvoid audio_reset(void);\n" });
    try cwd.writeFile(init.io, .{ .sub_path = project ++ "/gain.c", .data = implementation });
    try cwd.writeFile(init.io, .{ .sub_path = project ++ "/voice.hpp", .data = voice_header });
    try cwd.writeFile(init.io, .{ .sub_path = project ++ "/voice.cpp", .data = voice_source });
    try cwd.writeFile(init.io, .{ .sub_path = project ++ "/player.c", .data = "#include \"gain.h\"\nint player(void) { return apply_gain(2,4); }\n" });
    workspace = try cwd.realPathFileAlloc(init.io, project, init.arena.allocator());
}

fn open(app: *App, file: []const u8) !void {
    const path = try std.fs.path.join(app.allocator, &.{ workspace, file });
    defer app.allocator.free(path);
    try app.openFile(path);
}
fn shot(app: *App, name: []const u8) !void {
    try capture.save(app.process.io, app.allocator, app.desk.main.renderer, name);
}
fn ctrlClick(app: *App, offset: usize) !void {
    const p = events.codePoint(app, offset);
    try events.mouseLeftWith(&app.desk.main, p, true, events.ctrl);
    try events.mouseLeftWith(&app.desk.main, p, false, events.ctrl);
}
fn expectPosition(app: *App, name: []const u8, byte: usize) !void {
    const doc = app.layer.ws.doc();
    if (std.mem.eql(u8, doc.name(), name) and doc.caret.pos == byte) return;
    std.debug.print("Expected {s} at {d}, got {s} at {d}\n", .{ name, byte, doc.name(), doc.caret.pos });
    return error.WrongJumpPosition;
}
fn goToLine(s: *App.Surface, line: []const u8) !void {
    try events.key(s, 'G', events.ctrl);
    try events.typeText(s, line);
    try events.key(s, api.VK_RETURN, .{});
}
fn verify(app: *App, blocks: usize, edges: usize) !void {
    const cache = &app.layer.visuals.flow;
    const doc = app.layer.ws.doc();
    if (cache.revision != doc.revision or cache.graph.blocks.len != blocks or cache.graph.edges.len != edges or
        cache.graph.missing != 0 or cache.graph.truncated or cache.layout.cells.len != blocks) return error.WrongControlFlow;
    for (0..blocks) |i| _ = try events.target(&app.desk.main, .{ .graph_node = i });
}

pub fn exercise(app: *App) !void {
    const now = app.time();
    if (now < next) return;
    const s = &app.desk.main;
    const layer = app.layer;
    const cache = &layer.visuals.flow;
    const types = &layer.visuals.classes;
    const doc = layer.ws.doc();
    const view = &layer.graph;
    errdefer std.debug.print("Visualization stage {d} file {s}, {d} nodes, {d} edges, region {?d}\n", .{ stage, layer.ws.doc().name(), cache.graph.blocks.len, cache.graph.edges.len, cache.current });
    if (stage != 0 and now - started > 12) return error.VisualizationTimeout;
    switch (stage) {
        0 => {
            app.sound.enabled = false;
            app.setLanguage(.zh);
            app.setRenderStyle(.matte);
            try app.command(.theme_dark);
            try app.command(.layout_graph);
            layer.view.reduced = true;
            app.selectItem(.doc(0));
        },
        1 => {
            if (!std.mem.eql(u8, doc.text(), llvm)) return error.WrongIR;
            try verify(app, 4, 4);
            try shot(app, "visual-llvm");
            const p = try events.target(s, .{ .graph_node = 1 });
            try events.click(s, p);
            if (doc.location().row != 6) return error.WrongLabel;
            try events.click(s, p);
            if (doc.location().row != 8) return error.WrongTerminator;
            try events.key(s, api.VK_LEFT, alt);
            if (doc.location().row != 6) return error.HistoryMissingGraphOrigin;
            try events.key(s, api.VK_RIGHT, alt);
            if (doc.location().row != 8) return error.HistoryMissingGraphDestination;
        },
        2 => {
            const p = try events.target(s, .{ .graph_node = 2 });
            try events.drag(s, p, .{ .x = p.x + 32, .y = p.y + 8 }, false);
            if (view.offsets[2].x <= 0 or doc.location().row != 8) return error.DragNavigated;
            try events.wheel(s, p, 120);
            if (view.zoom <= 1) return error.NoZoom;
        },
        3 => {
            try app.command(.graph_reset);
            try events.click(s, try events.target(s, .{ .graph_step = true }));
        },
        4 => {
            if (cache.current != 1 or view.zoom != 1 or view.offsets[2].x != 0) return error.WrongFunction;
            try verify(app, 3, 3);
            try shot(app, "visual-loop");
            try events.click(s, try events.target(s, .{ .graph_step = false }));
        },
        5 => {
            try verify(app, 4, 4);
            doc.move(doc.startOf(18), false);
        },
        6 => {
            if (cache.current != 1) return error.CaretNotFollowed;
            try open(app, "accumulate.mlir");
            try app.command(.theme_light);
            app.setLanguage(.en);
        },
        7 => {
            try verify(app, 4, 4);
            try shot(app, "visual-mlir");
            try events.click(s, try events.target(s, .{ .graph_node = 2 }));
            if (doc.location().row != 7) return error.WrongMlirBlock;
            try open(app, "filter.mir");
            try app.command(.theme_dark);
            app.setLanguage(.zh);
        },
        8 => {
            try verify(app, 4, 4);
            try shot(app, "visual-mir");
            try events.click(s, try events.target(s, .{ .graph_node = 3 }));
            if (doc.location().row != 15) return error.WrongMachineBlock;
            try app.command(.layout_studio);
            app.selectItem(.graph);
            app.selectItem(.doc(layer.ws.active));
        },
        9 => {
            try shot(app, "visual-narrow");
            try open(app, "mixer.zig");
        },
        10 => {
            if (doc.index.imports.items.len != 2) return error.ImportsMissing;
            try shot(app, "visual-imports");
            const p = try events.target(s, .{ .graph_node = 1 });
            try events.click(s, p);
            if (doc.location().row != 1) return error.WrongImport;
            try events.click(s, p);
        },
        11 => {
            if (!std.mem.eql(u8, doc.name(), "filter.zig")) return error.WrongDefinition;
            try app.command(.layout_graph);
            try open(app, "effect.hpp");
            layer.ws.doc().jump(layer.ws.doc().startOf(3) + 6);
        },
        12 => {
            if (types.pending() or types.stamp == null) return;
            if (layer.visuals.modes.active != .hierarchy or types.count != 2 or types.graph.nodes.len != 5 or types.graph.edges.len != 4) return error.WrongCppHierarchy;
            for (types.graph.nodes, 0..) |node, i| {
                if (node.kind == null) return error.UnresolvedCppBase;
                _ = try events.target(s, .{ .graph_node = i });
            }
            try shot(app, "visual-classes");
            try events.click(s, try events.target(s, .{ .graph_mode = .dependencies }));
        },
        13 => {
            if (layer.visuals.modes.active != .dependencies) return error.ImportsNotSelected;
            _ = try events.target(s, .{ .graph_node = @import("../workbench/visualization/imports.zig").source });
            try events.click(s, try events.target(s, .{ .graph_mode = .hierarchy }));
        },
        14 => {
            if (layer.visuals.modes.active != .hierarchy) return error.HierarchyNotSelected;
            try events.click(s, try events.target(s, .{ .graph_step = true }));
        },
        15 => {
            if (types.current != 1 or types.graph.nodes.len != 4 or doc.location().row != 8) return error.WrongCppScope;
            for (types.graph.nodes, 0..) |node, i| {
                if (std.mem.eql(u8, node.name, "AudioNode")) {
                    try events.click(s, try events.target(s, .{ .graph_node = i }));
                    break;
                }
            } else return error.NoBase;
        },
        16 => {
            if (!std.mem.eql(u8, doc.name(), "node.hpp") or doc.location().row != 1 or doc.caret.pos != doc.startOf(1) + 6) return error.WrongParent;
            try open(app, "Engine.java");
            try app.command(.theme_light);
            app.setLanguage(.en);
        },
        17 => {
            if (types.pending() or types.stamp == null) return;
            if (types.graph.nodes.len != 4 or types.graph.edges.len != 3) return error.WrongJavaHierarchy;
            var implements: usize = 0;
            for (types.graph.edges) |edge| implements += @intFromBool(edge.implementation);
            if (implements != 1) return error.WrongInterface;
            try shot(app, "visual-interface");
            try app.command(.layout_studio);
            try app.command(.theme_dark);
            app.setLanguage(.zh);
            try open(app, "bridge.zig");
        },
        18 => {
            try ctrlClick(app, std.mem.find(u8, bridge, "apply_gain").? + 3);
            if (layer.language.native == null) return error.DidNotStartNative;
            // Moving the caret before delivery must suppress the old target.
            doc.move(0, false);
        },
        19 => {
            if (layer.language.native != null) return;
            if (!std.mem.eql(u8, doc.name(), "bridge.zig") or doc.caret.pos != 0) return error.StaleNativeJump;
            try ctrlClick(app, std.mem.find(u8, bridge, "apply_gain").? + 3);
        },
        20 => {
            if (layer.language.native != null) return;
            if (!std.mem.eql(u8, doc.name(), "gain.c") or doc.caret.pos != std.mem.find(u8, implementation, "apply_gain").?) return error.WrongNativeDefinition;
            const v = &layer.view;
            if (@abs(ui.cy(v.bounds) - (v.popupOrigin(doc).y - v.line_height * 0.5)) > 0.5) return error.JumpNotCentered;
            try shot(app, "visual-zig-c");
            const depth = layer.views.active().jumps.cursor;
            try events.key(s, api.VK_LEFT, alt);
            try expectPosition(app, "bridge.zig", std.mem.find(u8, bridge, "apply_gain").? + 3);
            try events.key(s, api.VK_RIGHT, alt);
            try expectPosition(app, "gain.c", std.mem.find(u8, implementation, "apply_gain").?);
            try open(app, "bridge.zig");
            if (layer.views.active().jumps.cursor != depth) return error.TabPollutedHistory;
        },
        21 => {
            doc.move(std.mem.findLast(u8, bridge, "audio_reset").? + 4, false);
            try app.command(.remote_definition);
        },
        22 => {
            if (layer.language.native != null) return;
            if (!std.mem.eql(u8, doc.name(), "gain.c") or doc.caret.pos != std.mem.find(u8, implementation, "audio_reset").?) return error.WrongExternJump;
            try open(app, "bridge.zig");
        },
        23 => {
            if (doc.index.imports.items.len != 1 or !doc.index.imports.items[0].c_include) return error.NoHeaderLink;
            try ctrlClick(app, std.mem.find(u8, bridge, "gain.h").? + 2);
            if (layer.language.native == null) return error.MissingHeaderClick;
        },
        24 => {
            if (layer.language.native != null) return;
            if (!std.mem.eql(u8, doc.name(), "gain.h") or doc.caret.pos != 0) return error.WrongHeaderJump;
            try open(app, "voice.hpp");
        },
        25 => {
            if (!std.mem.eql(u8, doc.name(), "voice.hpp")) return error.WrongCppHeader;
            for ([_]usize{ 2, 4, 5, 6, 10, 13, 15, 17, 20 }) |row| _ = try events.target(s, .{ .related = row });
            const breakpoint = try events.target(s, .{ .breakpoint = 6 });
            const number = try events.target(s, .{ .gutter = 6 });
            const link = try events.target(s, .{ .related = 6 });
            const fold = try events.target(s, .{ .fold = 2 });
            if (!(breakpoint.x < number.x and number.x < link.x and link.x < fold.x)) return error.BadGutterOrder;
            try shot(app, "visual-gutter");
            try events.click(s, try events.target(s, .{ .related = 6 }));
            if (layer.language.relation == null) return error.MissingRelated;
            doc.move(0, false);
        },
        26 => {
            if (layer.language.relation != null) return;
            if (!std.mem.eql(u8, doc.name(), "voice.hpp") or doc.caret.pos != 0) return error.StaleRelatedJump;
            try events.click(s, try events.target(s, .{ .related = 6 }));
        },
        27 => {
            if (layer.language.relation != null) return;
            if (!std.mem.eql(u8, doc.name(), "voice.cpp") or doc.caret.pos != std.mem.find(u8, voice_source, "gain(float").?) return error.WrongCppOverload;
            const v = &layer.view;
            if (@abs(ui.cy(v.bounds) - (v.popupOrigin(doc).y - v.line_height * 0.5)) > 0.5) return error.ImplementationNotCentered;
            try shot(app, "visual-implementation");
            const point: ui.Point = .{ .x = ui.cx(v.bounds), .y = ui.cy(v.bounds) };
            try events.sideClick(s, point, false);
            try expectPosition(app, "voice.hpp", std.mem.find(u8, voice_header, "gain(float").?);
            try events.sideClick(s, point, true);
            try expectPosition(app, "voice.cpp", std.mem.find(u8, voice_source, "gain(float").?);
            try events.click(s, try events.target(s, .{ .related = doc.location().row }));
        },
        28 => {
            if (layer.language.relation != null) return;
            if (!std.mem.eql(u8, doc.name(), "voice.hpp") or doc.caret.pos != std.mem.find(u8, voice_header, "gain(float").?) return error.WrongDeclaration;
            try events.click(s, try events.target(s, .{ .related = 2 }));
        },
        29 => {
            if (layer.language.relation != null) return;
            const o = &app.overlay;
            if (o.mode != .references or !o.related or o.count != 2) return error.WrongSubclasses;
            try shot(app, "visual-related");
            try events.typeText(s, "Bass");
            if (o.count != 1) return error.BadSymbolFilter;
            try events.key(s, @import("win").api.VK_RETURN, .{});
        },
        30 => {
            if (!std.mem.eql(u8, doc.name(), "voice.cpp") or doc.caret.pos != std.mem.find(u8, voice_source, "Bass").?) return error.WrongSubclass;
            try open(app, "voice.hpp");
        },
        31 => {
            try app.command(.theme_light);
        },
        32 => {
            try shot(app, "visual-gutter-light");
            try events.click(s, try events.target(s, .{ .related = 10 }));
        },
        33 => {
            if (layer.language.relation != null) return;
            if (doc.location().row != 13 or doc.caret.pos != std.mem.find(u8, voice_header, "Channel<float>").?) return error.WrongSpecialization;
            try events.click(s, try events.target(s, .{ .related = 13 }));
        },
        34 => {
            if (layer.language.relation != null) return;
            if (doc.location().row != 10) return error.WrongPrimaryTemplate;
            try events.click(s, try events.target(s, .{ .related = 4 }));
        },
        35 => {
            if (layer.language.relation != null) return;
            if (!app.overlay.related or app.overlay.count != 2) return error.WrongOverrides;
            try events.typeText(s, "Synth");
            if (app.overlay.count != 1) return error.WrongOverrideFilter;
            try events.key(s, @import("win").api.VK_RETURN, .{});
        },
        36 => {
            if (!std.mem.eql(u8, doc.name(), "voice.hpp") or doc.location().row != 17) return error.WrongMethod;
            try events.click(s, try events.target(s, .{ .related = 20 }));
        },
        37 => {
            if (layer.language.relation != null) return;
            if (!std.mem.eql(u8, doc.name(), "voice.cpp") or doc.caret.pos != std.mem.find(u8, voice_source, "Spectrum").?) return error.WrongForward;
            // Close the starting tab. Back must reopen it with a new uid,
            // even after another document has taken over its old tab index.
            const history = &layer.views.active().jumps;
            const old_uid = history.target(false).?.uid;
            const previous = layer.ws.findUid(old_uid) orelse return error.MissingJumpOrigin;
            try app.act(.{ .close = previous });
            try events.key(s, api.VK_LEFT, alt);
            try expectPosition(app, "voice.hpp", std.mem.find(u8, voice_header, "Spectrum").?);
            if (layer.ws.doc().uid == old_uid) return error.DidNotReopen;
            try events.key(s, api.VK_RIGHT, alt);
            try expectPosition(app, "voice.cpp", std.mem.find(u8, voice_source, "Spectrum").?);
            try goToLine(s, "2");
            try goToLine(s, "8");
            try events.key(s, api.VK_LEFT, alt);
            try expectPosition(app, "voice.cpp", layer.ws.doc().startOf(1));
            try events.key(s, api.VK_LEFT, alt);
            try expectPosition(app, "voice.cpp", std.mem.find(u8, voice_source, "Spectrum").?);
            try events.key(s, api.VK_RIGHT, alt);
            try goToLine(s, "5");
            try events.key(s, api.VK_RIGHT, alt);
            try expectPosition(app, "voice.cpp", layer.ws.doc().startOf(4));
            if (history.target(true) != null) return error.HistoryBranchNotPruned;
            try events.key(s, 'V', events.ctrl_alt);
        },
        38 => {
            if (layer.views.current == 0 or layer.views.active().jumps.target(false) != null) return error.SharedJumpHistory;
            try events.key(s, api.VK_LEFT, alt);
            try expectPosition(app, "voice.cpp", doc.startOf(4));
            try goToLine(s, "11");
            // Wrap from the last view to the first with its history intact.
            try events.key(s, api.VK_DOWN, events.ctrl);
        },
        39 => {
            if (layer.views.current != 0) return error.OriginalViewMissing;
            try events.key(s, api.VK_LEFT, alt);
            try expectPosition(app, "voice.cpp", doc.startOf(1));
            try events.key(s, api.VK_RIGHT, alt);
            try expectPosition(app, "voice.cpp", doc.startOf(4));
            for (layer.ws.tabs.items) |*d| if (d.dirty()) return error.SourceChanged;
            std.debug.print("Code navigation OK: Alt arrows, mouse side buttons, graph, Ctrl click, gutter, reopen, multi-step branching and view isolation\n", .{});
            std.debug.print("Visualization native OK: IR, hierarchy, imports, Zig to C, stale results, C++ gutter, overloads, subclasses, overrides, templates and forward declarations\n", .{});
            return app.command(.quit);
        },
        else => unreachable,
    }
    stage += 1;
    started = now;
    next = now + 0.28;
    app.desk.startAnimation(now, 0.4);
    app.desk.invalidate();
}
