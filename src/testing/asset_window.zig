//! Native round trips use only files under .zig-cache/asset-window.
//! Application libraries are never loaded as part of the binary probe.
const std = @import("std");
const api = @import("win").api;
const App = @import("../workbench/app.zig");
const events = @import("input.zig");
const ui = @import("../workbench/interface.zig");
const capture = @import("frame_capture.zig");
const Doc = @import("../editor/document.zig");
const scenario = @import("scenario.zig").spec(.assets);
const project = scenario.base ++ "/project";
const config = scenario.state ++ "/config";
const sample =
    \\// Render metadata.
    \\
    \\struct Frame {
    \\    char tag;
    \\    float gain;
    \\    double time;
    \\    unsigned short flags;
    \\};
    \\
    \\int render();
;
var stage: usize = 0;
var next: f32 = 0;
var root: []const u8 = "";
var edited: usize = 0;
var code_offset: usize = 0;
var first_byte: u8 = 0;
var instruction_offset: usize = 0;
var browser_height: f32 = 0;
var scrubbed_pc = false;
const quiet_bands = [_]f32{ 0.09, 0.16, 0.24, 0.18, 0.31, 0.23, 0.06, 0.18, 0.22, 0.21, 0.10, 0.22, 0.14, 0.05 };
var saw_peak = false;

pub fn prepare(init: std.process.Init) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(init.io, project);
    try cwd.createDirPath(init.io, config);
    root = try cwd.realPathFileAlloc(init.io, project, init.arena.allocator());
    try cwd.writeFile(init.io, .{ .sub_path = config ++ "/preferences.json", .data = "{}" });
    try cwd.writeFile(init.io, .{ .sub_path = scenario.entry.?, .data = sample });
    try cwd.writeFile(init.io, .{ .sub_path = project ++ "/!unsupported", .data = "PK\x03\x04\x00" });
    try cwd.copyFile("assets/icons/zide.png", cwd, project ++ "/Logo.PNG", init.io, .{});
    try cwd.copyFile("assets/icons/zide.ico", cwd, project ++ "/Logo.ico", init.io, .{});
    try cwd.copyFile(project ++ "/preview.dll", cwd, project ++ "/preview-copy.dll", init.io, .{});
    try cwd.copyFile(project ++ "/preview-elf", cwd, project ++ "/elf-copy", init.io, .{});
}

fn open(app: *App, file: []const u8) !void {
    const path = try std.fs.path.join(app.allocator, &.{ root, file });
    defer app.allocator.free(path);
    try app.openFile(path);
}

fn shot(app: *App, name: []const u8) !void {
    try capture.save(app.process.io, app.allocator, app.desk.main.renderer, name);
}

fn exerciseStrips(app: *App, doc: *Doc) !void {
    const s = &app.desk.main;
    const bin = &doc.binary.?;
    var tracks: usize = 0;
    for (s.controls.hits.items) |hit| {
        if (hit.action != .binary or hit.action.binary != .scrub) continue;
        const track = hit.action.binary.scrub;
        const y = ui.cy(hit.bounds);
        const start = ui.Point{ .x = track.position(bin.cursor, bin.bytes.len), .y = y };
        try events.mouseLeft(s, start, true);
        try events.dragTo(s, .{ .x = track.x + track.width * 0.5, .y = y }, false);
        if (bin.cursor < bin.bytes.len * 48 / 100 or bin.cursor > bin.bytes.len * 52 / 100) return error.MapNotFollowing;
        if (bin.selected_section != bin.info.sectionAt(bin.cursor)) return error.MapSectionMismatch;
        // Releasing outside the strip must still apply the final byte.
        try events.mouseLeft(s, .{ .x = track.x + track.width + 5, .y = y + 35 }, false);
        if (bin.cursor != bin.bytes.len - 1) return error.MapEndMismatch;
        try events.drag(s, .{ .x = track.x + track.width - 1, .y = y }, .{ .x = track.x - 3, .y = y }, false);
        if (bin.cursor != 0 or doc.dirty() or !app.layer.frame.dock.isActive(.graph)) return error.MapMovedDocument;
        tracks += 1;
    }
    if (tracks != 2) return error.MissingSectionStrip;
}

fn hasRecordButton(s: *const App.Surface) bool {
    for (s.controls.hits.items) |hit| {
        if (hit.action == .binary and hit.action.binary == .record) return true;
    }
    return false;
}

fn editSample(app: *App, doc: *Doc) !void {
    const s = &app.desk.main;
    const model = &doc.binary.?;
    edited = std.mem.find(u8, model.bytes, "Zide preview fixture") orelse return error.MarkerMissing;
    try events.key(s, 'G', events.ctrl);
    if (model.go == null) return error.OffsetPromptNotOpened;
    var buf: [24]u8 = undefined;
    try events.typeText(s, try std.fmt.bufPrint(&buf, "{X}", .{edited}));
    try events.key(s, api.VK_RETURN, .{});
    if (model.cursor != edited) return error.WrongByte;
    try events.typeText(s, "7");
    if (doc.dirty() or model.pending == null) return error.PartialByte;
    try events.typeText(s, "A");
    if (!doc.dirty() or model.bytes[edited] != 'z' or model.modified_count != 1) return error.BadByte;
    try events.key(s, 'Z', events.ctrl);
    if (doc.dirty() or model.bytes[edited] != 'Z') return error.HexUndo;
    try events.key(s, 'Z', .{ .control = true, .shift = true });
    if (!doc.dirty() or model.bytes[edited] != 'z') return error.HexRedo;
}

fn verifySaved(app: *App, doc: *Doc, original: []const u8) !void {
    const a = app.allocator;
    const io = app.process.io;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, original, a, .limited(Doc.Binary.max_bytes + 1));
    defer a.free(bytes);
    if (bytes[edited] != 'Z') return error.InvalidFixture;
    bytes[edited] = 'z';
    var saved = try Doc.openFile(a, io, doc.path);
    defer saved.deinit();
    if (doc.dirty() or saved.binary == null or !std.mem.eql(u8, saved.binary.?.bytes, bytes)) return error.SavedBytesDiffer;
}

pub fn exercise(app: *App) !void {
    const now = app.time();
    if (now < next) return;
    const layer = app.layer;
    const ws = &layer.ws;
    const doc = ws.doc();
    const modes = &layer.visuals.modes;
    const memory = &layer.visuals.memory;
    const s = &app.desk.main;
    errdefer std.debug.print("Asset stage {d}, view {any}, compile error {any}\n", .{ stage, modes.active, memory.failure });
    if (now > 60) return error.AssetTimeout;
    switch (stage) {
        0 => {
            app.sound.enabled = false;
            app.setLanguage(.zh);
            try app.command(.theme_dark);
            try app.command(.layout_graph);
            app.selectItem(.doc(ws.active));
        },
        1 => {
            for ([_][]const u8{ "Logo.PNG", "preview-copy.dll", "elf-copy", "libpreview.a" }) |name| {
                const path = try std.fs.path.join(app.allocator, &.{ root, name });
                defer app.allocator.free(path);
                const idx = ws.findEntry(path) orelse return error.UnindexedAsset;
                const entry = &ws.entries()[idx];
                if (entry.searchable() or entry.catalog.preview != null or entry.catalog.symbols.len != 0) return error.AssetIndexedAsCode;
            }
            if (modes.active != .dependencies or events.findTarget(s, .{ .graph_mode = .class_layout }) != null) return error.ClassOutsideDeclaration;
            if (layer.visuals.classes.key != null or layer.visuals.classes.job != null) return error.PrematureIndex;
            doc.jump(std.mem.find(u8, doc.text(), "Frame").?);
        },
        2 => {
            if (modes.active != .hierarchy) return error.HierarchyNotSelected;
            try events.click(s, try events.target(s, .{ .graph_mode = .class_layout }));
        },
        3 => {
            if (modes.active != .class_layout) return error.MissingClassView;
            if (memory.failure) |err| {
                if (memory.value()) |value| std.debug.print("Layout: {s}\n", .{value.diagnostic});
                return err;
            }
            const result = memory.value() orelse return;
            if (result.size != 24 or result.alignment != 8 or result.padding != 72 or result.rows.len != 6) return error.LayoutMismatch;
            try shot(app, "class-layout");
            try events.click(s, try events.target(s, .{ .graph_node = 2 }));
            if (doc.location().row != 4) return error.FieldNavigation;
            doc.move(doc.startOf(7), false);
            try doc.insert("    int count;\n");
            doc.jump(doc.startOf(7) + 9);
        },
        4 => {
            if (memory.failure) |err| return err;
            const result = memory.value() orelse return;
            if (result.rows.len == 6) return;
            if (result.size != 24 or result.padding != 40 or result.rows.len != 7) return error.LiveLayout;
            try doc.undo(false);
            doc.jump(std.mem.find(u8, doc.text(), "render").?);
        },
        5 => {
            if (modes.active != .dependencies or modes.options.len != 1 or layer.visuals.classes.current != null) return error.StaleClass;
            doc.jump(doc.startOf(3) + 5);
        },
        6 => {
            if (modes.active != .class_layout) return error.LostLayoutSelection;
            try app.command(.layout_studio);
            try open(app, "Logo.PNG");
        },
        7 => {
            const image = &(doc.image orelse return error.ImageMissing);
            if (!image.view.fitting or image.bitmap.source_width < 500) return error.ImageNotFit;
            if (layer.panel_info.contains(.image)) return error.ImageInfoDefault;
            try shot(app, "image-view");
            const toggle = try events.target(s, .{ .panel_info = .image });
            try events.click(s, toggle);
            if (!layer.panel_info.contains(.image)) return error.ImageInfoFailed;
            try events.click(s, toggle);
            const canvas = try events.target(s, .image_canvas);
            const old = image.view.zoom;
            try events.wheel(s, canvas, 480);
            if (doc.image.?.view.zoom <= old) return error.ImageZoom;
            try events.drag(s, canvas, .{ .x = canvas.x - 50, .y = canvas.y - 37 }, false);
            if (doc.image.?.view.pan.y >= 0) return error.ImagePan;
            try events.click(s, try events.target(s, .{ .image_action = .actual }));
            if (doc.image.?.view.zoom != 1) return error.ImageActualSize;
            try events.click(s, try events.target(s, .{ .image_action = .fit }));
            if (!doc.image.?.view.fitting) return error.ImageFit;
            try events.typeText(s, "read only");
            if (doc.dirty() or doc.text().len != 0) return error.ImageChanged;
            if (doc.save(ws.io, doc.path, false)) return error.ImageNotProtected else |err| if (err != error.ReadOnlyImage) return err;
            try open(app, "Logo.ico");
        },
        8 => {
            if (doc.image == null or doc.image.?.bitmap.source_width != 256) return error.IconResolution;
            try app.command(.layout_graph);
            try open(app, "preview-copy.dll");
        },
        9 => {
            const model = &(doc.binary orelse return error.MissingBinary);
            if (model.info.format != .pe64 or modes.active != .sections or model.info.sections.items.len < 2) return error.PEFormat;
            if (!events.drawnText(s, "暂无大纲") or events.drawnText(s, "文件属性")) return error.DuplicateInspector;
            if (hasRecordButton(s)) return error.SectionDetailsVisible;
            try exerciseStrips(app, doc);
            try events.click(s, try events.target(s, .{ .binary = .{ .section = 1 } }));
            if (doc.binary.?.selected_section != 1) return error.SectionHit;
            try editSample(app, doc);
        },
        10 => {
            try shot(app, "binary-sections");
            try events.key(s, 'S', events.ctrl);
            try verifySaved(app, doc, project ++ "/preview.dll");
            try events.click(s, try events.target(s, .{ .graph_mode = .distribution }));
        },
        11 => {
            if (modes.active != .distribution) return error.WrongDistribution;
            if (doc.binary.?.distributionPending()) return;
            try shot(app, "binary-distribution");
            try open(app, "elf-copy");
        },
        12 => {
            if (doc.binary == null or doc.binary.?.info.format != .elf64 or modes.active != .sections) return error.ELFFormat;
            try editSample(app, doc);
            try events.key(s, 'S', events.ctrl);
            try verifySaved(app, doc, project ++ "/preview-elf");
        },
        13 => {
            try shot(app, "binary-elf");
            try open(app, "libpreview.a");
        },
        14 => {
            if (doc.binary == null or doc.binary.?.info.format != .archive or doc.binary.?.info.sections.items.len == 0) return error.ArchiveFormat;
            try open(app, "preview-copy.dll");
        },
        15 => {
            if (modes.active != .distribution) return error.LostFileChoice;
            try open(app, "sample.cpp");
            // Feed the native title bar a reproducible transient without audio playback.
            _ = app.monitor.spectrum.update(1000, true, &quiet_bands);
            _ = app.monitor.spectrum.update(1020, false, &.{ 0.21, 0.44, 0.85, 0.29, 0.61, 0.32, 0.11, 0.84, 0.36, 0.58, 0.12, 0.75, 0.23, 0.05 });
        },
        16 => {
            if (modes.active != .class_layout) return error.LostClassView;
            if (app.monitor.spectrum.opacity() != 1) return error.MissingSpectrum;
            const spectrum = &app.monitor.spectrum;
            if (!saw_peak) {
                if (spectrum.levels[2] < 0.85) return error.WeakSpectrumAttack;
                try shot(app, "audio-spectrum");
                for (1..7) |i| _ = spectrum.update(1020 + 20 * i, false, &quiet_bands);
                saw_peak = true;
                next = now + 0.12;
                app.desk.invalidate();
                return;
            }
            if (spectrum.levels[2] > 0.4) return error.MissingSpectrumRelease;
            try shot(app, "audio-release");
            _ = spectrum.update(1160, true, null);
        },
        17 => {
            if (app.monitor.spectrum.opacity() != 0) return error.StaleSpectrum;
            try shot(app, "audio-idle");
            try open(app, "preview-copy.dll");
        },
        18 => try events.click(s, try events.target(s, .{ .graph_mode = .directories })),
        19 => {
            const bin = &doc.binary.?;
            if (modes.active != .directories or bin.info.directories.items.len < 2) return error.NoDirectories;
            try events.click(s, try events.target(s, .{ .binary = .{ .directory = 0 } }));
            if (bin.cursor != bin.info.directories.items[0].offset) return error.BadDirectory;
        },
        20 => {
            try shot(app, "pe-directories");
            try events.click(s, try events.target(s, .{ .graph_mode = .libraries }));
        },
        21 => {
            const links = &doc.binary.?.links;
            if (modes.active != .libraries or !links.valid or links.libraries.items.len == 0) return error.NoImports;
            const lib = links.libraries.items[0];
            if (!std.ascii.eqlIgnoreCase(lib.name, "kernel32.dll") or lib.count == 0) return error.BadImport;
            try shot(app, "pe-dependencies");
            try events.click(s, try events.target(s, .{ .binary = .{ .members = 0 } }));
        },
        22 => {
            if (modes.active != .symbols or layer.visuals.binary.matches.items.len != doc.binary.?.links.libraries.items[0].count) return error.BadSymbolFilter;
            try events.click(s, try events.target(s, .{ .binary = .all_symbols }));
        },
        23 => {
            try shot(app, "pe-symbols");
            try events.click(s, try events.target(s, .{ .binary = .query }));
            try events.typeText(s, "pREVIEWsIZE");
        },
        24 => {
            const bin = &doc.binary.?;
            if (layer.visuals.binary.matches.items.len != 1 or bin.pending != null or bin.dirty()) return error.QueryEditedFile;
            const id = layer.visuals.binary.matches.items[0];
            const sym = &bin.links.symbols.items[id];
            if (!std.mem.eql(u8, sym.name, "previewSize")) return error.WrongName;
            code_offset = sym.location(&bin.info) orelse return error.NoSymbolBody;
            first_byte = bin.bytes[code_offset];
            try shot(app, "pe-symbol-search");
            try events.click(s, try events.target(s, .{ .binary = .{ .symbol = id } }));
            if (bin.cursor != code_offset or !layer.frame.dock.isActive(.disassembly)) return error.NoLinkedCode;
        },
        25 => {
            try verifyAssembly(app);
            const offline = &layer.debug_panel.offline;
            instruction_offset = offline.offset(1) orelse return error.MissingSecondInstruction;
            try shot(app, "pe-export");
            try events.click(s, try events.target(s, .{ .debug_item = .{ .file_instruction = 1 } }));
            if (doc.binary.?.cursor != instruction_offset) return error.WrongInstructionOffset;
        },
        26 => {
            const bin = &doc.binary.?;
            const view = &layer.debug_panel.offline;
            if (view.result.current != 1) return error.DisassemblyNotLinked;
            const span = view.instructionSpan() orelse return error.MissingInstruction;
            if (span.first != instruction_offset or span.end <= span.first + 1) return error.IncompleteByteSelection;
            try shot(app, "pe-disassembly");
            try events.click(s, try events.target(s, .{ .panel_info = .disassembly }));
            if (!layer.panel_info.contains(.disassembly) or layer.panel_info.contains(.hex)) return error.PanelInfoLeaked;
            try events.click(s, try events.target(s, .{ .binary = .{ .byte = span.end - 1 } }));
            if (bin.cursor != span.end - 1) return error.MissedOperand;
        },
        27 => {
            const bin = &doc.binary.?;
            const view = &layer.debug_panel.offline;
            if (!scrubbed_pc) {
                if (view.result.current != 1 or view.instructionSpan().?.first != instruction_offset) return error.IncorrectOperandPC;
                try shot(app, "pe-disassembly-info");
                try events.click(s, try events.target(s, .{ .panel_info = .disassembly }));
                // The graph is behind the disassembler, so this is the hex strip.
                for (s.controls.hits.items) |hit| {
                    if (hit.action != .binary or hit.action.binary != .scrub) continue;
                    const track = hit.action.binary.scrub;
                    const y = ui.cy(hit.bounds);
                    const x = track.position(code_offset + 9, bin.bytes.len);
                    try events.drag(s, .{ .x = track.x + 5, .y = y }, .{ .x = x, .y = y }, false);
                    break;
                } else return error.MissingSectionStrip;
                if (bin.cursor == instruction_offset or bin.info.codeAt(bin.cursor) == null) return error.MissedInstructionScrub;
                scrubbed_pc = true;
                next = now + 0.2;
                app.desk.invalidate();
                return;
            }
            const span = view.instructionSpan() orelse return error.ScrubbedInstructionUnavailable;
            if (bin.cursor < span.first or bin.cursor >= span.end or !layer.frame.dock.isActive(.disassembly)) return error.ScrubDidNotFollow;
            try shot(app, "pe-scrub");
            bin.jumpCode(code_offset);
            try bin.setByte(code_offset, 0x90);
            doc.syncBinary();
        },
        28 => {
            try verifyAssembly(app);
            const offline = &layer.debug_panel.offline;
            if (!std.mem.startsWith(u8, offline.result.items[0].text, "nop")) return error.StaleInstruction;
            doc.binary.?.undo(false);
            doc.syncBinary();
        },
        29 => {
            try verifyAssembly(app);
            if (doc.dirty() or doc.binary.?.bytes[code_offset] != first_byte or std.mem.startsWith(u8, layer.debug_panel.offline.result.items[0].text, "nop")) return error.StaleUndo;
            try events.click(s, try events.target(s, .cmd(.graph)));
        },
        30 => {
            if (!layer.frame.dock.isActive(.graph)) return error.MissingGraph;
            try events.click(s, try events.target(s, .{ .graph_mode = .sections }));
        },
        31 => {
            const bin = &doc.binary.?;
            const id = bin.info.sectionAt(code_offset).?;
            code_offset = bin.info.sections.items[id].target();
            try events.click(s, try events.target(s, .{ .binary = .{ .section = id } }));
        },
        32 => {
            try verifyAssembly(app);
            app.selectItem(.graph);
            try open(app, "elf-copy");
        },
        33 => try events.click(s, try events.target(s, .{ .graph_mode = .segments })),
        34 => {
            const bin = &doc.binary.?;
            if (modes.active != .segments or bin.info.programs.items.len < 3 or bin.info.segments) return error.MissingSegments;
            try shot(app, "elf-segments");
            for (bin.info.programs.items, 0..) |*segment, i| {
                if (bin.info.programCode(segment)) |at| {
                    code_offset = at;
                    try events.click(s, try events.target(s, .{ .binary = .{ .program = i } }));
                    break;
                }
            } else return error.NoExecutableSegment;
        },
        35 => {
            try verifyAssembly(app);
            try shot(app, "elf-disassembly");
            app.selectItem(.graph);
        },
        36 => try events.click(s, try events.target(s, .{ .graph_mode = .libraries })),
        37 => {
            const links = &doc.binary.?.links;
            if (!links.valid or links.libraries.items.len < 2) return error.NoELFDependencies;
            for (links.libraries.items) |lib| {
                if (lib.kind == .needed and std.mem.find(u8, lib.name, "preview_dep") != null) break;
            } else return error.WrongELFDependency;
            try shot(app, "elf-dependencies");
            try events.click(s, try events.target(s, .{ .graph_mode = .symbols }));
        },
        38 => {
            const links = &doc.binary.?.links;
            if (links.malformed or links.symbols.items.len < 3) return error.NoELFSymbols;
            for (links.symbols.items) |sym| {
                if (sym.role == .imported and std.mem.eql(u8, sym.name, "previewOffset")) break;
            } else return error.WrongELFSymbol;
            try shot(app, "elf-symbols");
            for (links.symbols.items, 0..) |*sym, id| {
                if (!std.mem.eql(u8, sym.name, "libraryValue")) continue;
                code_offset = sym.codeOffset(&doc.binary.?.info) orelse return error.UnmappedELFCode;
                try events.click(s, try events.target(s, .{ .binary = .{ .symbol = id } }));
                break;
            } else return error.MissingExport;
        },
        39 => {
            try verifyAssembly(app);
            const dock = &layer.frame.dock;
            const target = dock.find(.doc(ws.active)) orelse return error.MissingHexEditor;
            if (!dock.move(.disassembly, .{ .target = target, .side = .center })) return error.CannotGroupDisassembly;
            app.selectItem(.disassembly);
        },
        40 => {
            try verifyAssembly(app);
            if (layer.frame.dock.isActive(.doc(ws.active))) return error.IncorrectEditorVisibility;
            instruction_offset = layer.debug_panel.offline.offset(1) orelse return error.MissingSecondInstruction;
            try events.click(s, try events.target(s, .{ .debug_item = .{ .file_instruction = 1 } }));
        },
        41 => {
            if (doc.binary.?.cursor != instruction_offset or !layer.frame.dock.isActive(.doc(ws.active))) return error.HiddenByteTarget;
            app.selectItem(.graph);
            try open(app, "libpreview.a");
        },
        42 => try events.click(s, try events.target(s, .{ .graph_mode = .symbols })),
        43 => {
            if (doc.binary.?.links.symbols.items.len == 0) return error.NoArchiveNames;
            if (hasRecordButton(s)) return error.SymbolDetailsVisible;
            browser_height = layer.browser.view.height;
            try events.click(s, try events.target(s, .{ .panel_info = .browser }));
            try events.click(s, try events.target(s, .{ .panel_info = .graph }));
        },
        44 => {
            if (!hasRecordButton(s) or layer.panel_info.contains(.hex)) return error.SymbolInspectorMissing;
            if (layer.browser.view.height >= browser_height) return error.MissingBrowserInfo;
            try shot(app, "archive-info");
            try events.click(s, try events.target(s, .{ .panel_info = .browser }));
            try events.click(s, try events.target(s, .{ .panel_info = .graph }));
            try events.click(s, try events.target(s, .{ .panel_info = .hex }));
        },
        45 => {
            if (hasRecordButton(s) or !layer.panel_info.contains(.hex)) return error.HexInfoFailed;
            if (layer.browser.view.height != browser_height) return error.ReservedBrowserFooter;
            try events.click(s, try events.target(s, .{ .panel_info = .hex }));
            const uid = doc.uid;
            for (ws.entries(), 0..) |entry, i| {
                if (!std.mem.eql(u8, entry.name(), "!unsupported")) continue;
                const pos = try events.target(s, .{ .browser = .{ .select = i } });
                app.click_time = -5;
                try events.click(s, pos);
                try events.click(s, pos);
                break;
            } else return error.MissingUnsupportedFile;
            if (ws.doc().uid != uid) return error.ReplacedTab;
        },
        46 => {
            if (!std.mem.eql(u8, app.overlay.notifications.latest() orelse "", "不支持的格式")) return error.WrongFormatNotice;
            const popup = app.toasts.latest().popup orelse return;
            try capture.save(app.process.io, app.allocator, popup.surface.renderer, "unsupported-format");
            app.setLanguage(.en);
            if (!std.mem.eql(u8, app.overlay.notifications.latest() orelse "", "Unsupported format")) return error.WrongFormatTranslation;
            app.setLanguage(.zh);
            app.selectItem(.details);
        },
        47 => {
            if (!events.drawnText(s, "文件属性")) return error.MissingInspector;
            std.debug.print("Section tracks, independent information drawers, empty outline, unsupported file notification and localization OK\n", .{});
            std.debug.print("PE directories, imports, filtered exports, ELF dependencies and programs, AR symbols, bidirectional LLVM disassembly, live edit undo and spectrum restoration OK\n", .{});
            std.debug.print("Live record layout, selection scope, field navigation, image zoom and pan, ICO, PE/ELF byte edits, AR and view switching OK\n", .{});
            return app.command(.quit);
        },
        else => unreachable,
    }
    stage += 1;
    next = now + 0.25;
    app.desk.startAnimation(now, 0.4);
    app.desk.invalidate();
}

fn verifyAssembly(app: *App) !void {
    const layer = app.layer;
    const bin = &layer.ws.doc().binary.?;
    const view = &layer.debug_panel.offline;
    if (view.error_state) |err| return err;
    const code = bin.info.codeAt(code_offset) orelse return error.InvalidCode;
    if (!layer.frame.dock.isActive(.disassembly) or bin.cursor != code_offset or view.revision != bin.revision or
        view.result.current == null or view.result.items[view.result.current.?].pc != code.address + (code_offset - code.offset)) return error.WrongStaticAddress;
}
