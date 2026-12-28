//! Run against the user's real sources. Never enter edit mode or save a
//! document. Startup routes layout and both indices into the benchmark cache.
const std = @import("std");
const api = @import("win").api;
const App = @import("../workbench/app.zig");
const events = @import("input.zig");
const key = events.key;
const capture = @import("frame_capture.zig");
const eql = std.mem.eql;
const Scenarios = @import("scenario.zig");
const scenario = Scenarios.spec(.llvm);
var stage: usize = 0;
var next: f32 = 0;
var started: f32 = 0;
var hovering = false;
var clicked_reference: usize = 0;
var graph_test = false;
var preview_checked = false;

pub fn checkArguments(proc: std.process.Init) !void {
    const args = try proc.minimal.args.toSlice(proc.arena.allocator());
    graph_test = eql(u8, proc.environ_map.get(scenario.flag.?) orelse "", Scenarios.llvm_graph_mode);
    const state: []const u8 = if (graph_test) Scenarios.llvm_graph_state else scenario.state;
    if (args.len != 2 or !eql(u8, proc.environ_map.get("ZIDE_STATE") orelse "", state)) return error.UnsafeBenchmarkArguments;
    const source = try std.fs.path.join(proc.arena.allocator(), &.{ args[1], "llvm", "lib", "IR", "Function.cpp" });
    if ((try std.Io.Dir.cwd().statFile(proc.io, source, .{})).kind != .file) return error.MissingLlvm;
}
fn shot(app: *App, name: []const u8) !void {
    try capture.save(app.process.io, app.allocator, app.desk.main.renderer, name);
}
pub fn exercise(app: *App) !void {
    if (graph_test) return exerciseGraphs(app);
    const now = app.time();
    if (now < next) return;
    next = now + 0.05;
    const s = &app.desk.main;
    const layer = app.layer;
    const ws = &layer.ws;
    const doc = ws.doc();
    const o = &app.overlay;
    errdefer std.debug.print("LLVM stage {d}, file {s}, overlay {s}, notice {s}\n", .{ stage, doc.name(), @tagName(o.mode), o.notifications.latest() orelse "-" });
    if (stage != 0 and now - started > 120) return error.LlvmWindowTimeout;
    if (doc.dirty()) return error.ModifiedSource;
    switch (stage) {
        0 => {
            app.sound.enabled = false;
            layer.session.workspace = scenario.state ++ "/layout.json";
            try app.command(.layout_reset);
            layer.view.reduced = true;
        },
        1 => {
            if (ws.files.names.records.len <= 4096) return;
            try key(s, 'P', events.ctrl);
            try events.typeText(s, "llvm/lib/IR/Function.cpp");
            if (o.count == 0 or o.results[0] != .entry or !eql(u8, ws.entries()[o.results[0].entry].name(), "Function.cpp")) return error.LlvmFileLookup;
        },
        2 => {
            try shot(app, "lsp-llvm-files");
            try key(s, api.VK_RETURN, .{});
        },
        3 => {
            if (!eql(u8, doc.name(), "Function.cpp")) return error.WrongSource;
            if (!doc.index.diagnostics_ready) return;
            for (doc.index.issues.items) |issue| if (issue.severity == .err) return error.LlvmDiagnostic;
            layer.view.minimap = true;
            app.editor_options.parameter_hints = true;
            app.editor_options.type_hints = true;
            const at = std.mem.find(u8, doc.text(), "auto ImportGUIDs = getImportGUIDs();") orelse return error.LlvmFixtureChanged;
            doc.jump(at);
        },
        4 => {
            const row = doc.rowAt(doc.caret.pos);
            const labels = doc.inlay_hints.line(doc.revision, row);
            if (labels.len == 0) return;
            if (labels[0].kind != .type_hint or labels[0].byte != doc.caret.pos + "auto ImportGUIDs".len - doc.startOf(row) or
                std.mem.find(u8, labels[0].text(), "DenseSet") == null) return error.WrongLlvmType;
            for (s.list.commands.items) |cmd| {
                if (cmd.paint == .text and eql(u8, cmd.paint.text.value, labels[0].text())) break;
            } else return;
            std.debug.print("LLVM inferred ImportGUIDs{s}, source unchanged\n", .{labels[0].text()});
            try shot(app, "lsp-llvm-types");
            const at = std.mem.find(u8, doc.text(), "setValueSubclassDataBit(14, false);") orelse return error.LlvmFixtureChanged;
            doc.jump(at);
        },
        5 => {
            const labels = doc.inlay_hints.line(doc.revision, doc.rowAt(doc.caret.pos));
            if (labels.len == 0) return;
            if (labels.len != 2 or !eql(u8, labels[0].text(), "Bit:") or !eql(u8, labels[1].text(), "On:")) return error.WrongLlvmParameter;
            std.debug.print("LLVM parameter names: {s} {s}, source unchanged\n", .{ labels[0].text(), labels[1].text() });
        },
        6 => {
            try shot(app, "lsp-llvm-parameters");
            try key(s, 0xdb, events.ctrl_alt);
            if (doc.visibleLines() >= doc.lineCount() or doc.index.folds.spans.items.len < 10) return error.MissingLlvmFolds;
            for (0..doc.visibleLines()) |visual| {
                const row = doc.index.folds.source(visual);
                if (row >= doc.lineCount() or doc.index.folds.hidden(row) or doc.index.folds.visual(row) != visual) return error.InvalidFoldPosition;
            }
            std.debug.print("LLVM folds: {d} physical -> {d} visible, {d} top-level folds\n", .{ doc.lineCount(), doc.visibleLines(), doc.index.folds.spans.items.len });
        },
        7 => {
            try shot(app, "lsp-llvm-folded");
            const at = std.mem.find(u8, doc.text(), "SmallVector<Type *> OverloadTys;") orelse return error.LlvmFixtureChanged;
            if (!doc.index.folds.hidden(doc.rowAt(at))) return error.ExpectedHiddenTarget;
            doc.jump(at + 2);
            if (doc.index.folds.hidden(doc.rowAt(at))) return error.TargetStillHidden;
        },
        8 => {
            const start = std.mem.find(u8, doc.text(), "SmallVector<Type *> OverloadTys;").?;
            // Passive hover preserves the earlier caret at +2. Ctrl-click
            // initiates the actual jump from the last letter of SmallVector.
            clicked_reference = start + "SmallVector".len - 1;
            const p = events.codePoint(app, clicked_reference);
            if (!hovering) {
                try shot(app, "lsp-llvm-source");
                try events.move(s, p);
                hovering = true;
                return;
            }
            const hover = &layer.language.hover;
            if (!try events.waitForHover(app, p)) return;
            if (doc.caret.pos != start + 2 or std.mem.find(u8, hover.preview.text(), "SmallVector") == null) return error.BadLlvmHover;
            if (!events.tooltipDrawn(s, "SmallVector")) return;
            try shot(app, "lsp-llvm-hover");
            try events.mouseLeftWith(s, p, true, events.ctrl);
            if (doc.caret.pos != clicked_reference) return error.WrongClickedReference;
            try events.mouseLeftWith(s, p, false, events.ctrl);
        },
        9 => {
            if (eql(u8, doc.name(), "Function.cpp")) return;
            if (!eql(u8, doc.name(), "SmallVector.h") or !std.mem.startsWith(u8, doc.text()[doc.caret.pos..], "SmallVector")) return error.WrongDefinition;
            try shot(app, "lsp-llvm-definition");
            std.debug.print("LLVM native hover + Ctrl+click -> {s}:{d}\n", .{ doc.name(), doc.rowAt(doc.caret.pos) + 1 });
        },
        10 => {
            const slot = layer.language.manager.forDoc(ws, doc) orelse return error.LostClangd;
            if (slot.session.progress.completed.load(.acquire) == 0) return;
            try key(s, 'T', events.ctrl);
            try events.typeText(s, "LoopVectorizePass");
        },
        11 => {
            if (o.mode != .search or o.scope != .symbols) return error.MissingSearch;
            if (o.count == 0 or o.results[0] != .language_hit) return;
            o.selected = for (o.results[0..o.count], 0..) |action, i| {
                if (action != .language_hit) continue;
                const hit = o.language_hits[action.language_hit];
                if (eql(u8, hit.name, "LoopVectorizePass") and eql(u8, std.fs.path.basename(hit.path), "LoopVectorize.h")) break i;
            } else return error.NoVectorizer;
        },
        12 => {
            try shot(app, "lsp-llvm-symbols");
            try key(s, api.VK_RETURN, .{});
        },
        13 => {
            if (!eql(u8, doc.name(), "LoopVectorize.h") or !std.mem.startsWith(u8, doc.text()[doc.caret.pos..], "LoopVectorizePass")) return error.WrongIndexedSymbol;
            try shot(app, "lsp-llvm-target");
            std.debug.print("LLVM native Ctrl+T -> {s}:{d}, {d} files, source buffers clean\n", .{ doc.name(), doc.rowAt(doc.caret.pos) + 1, ws.files.names.records.len });
            const target = doc.caret.pos;
            const point = events.codePoint(app, target);
            try key(s, api.VK_LEFT, .{ .alt = true });
            if (!eql(u8, ws.doc().name(), "SmallVector.h")) return error.LostSymbolOrigin;
            const definition = ws.doc().caret.pos;
            try events.sideClick(s, point, false);
            if (!eql(u8, ws.doc().name(), "Function.cpp")) return error.LostDefinitionOrigin;
            if (ws.doc().caret.pos != clicked_reference) return error.WrongOriginalCaret;
            if (ws.doc().index.folds.hidden(ws.doc().rowAt(clicked_reference))) return error.HiddenOriginalCaret;
            try events.sideClick(s, point, true);
            if (!eql(u8, ws.doc().name(), "SmallVector.h") or ws.doc().caret.pos != definition) return error.WrongDefinitionReplay;
            try key(s, api.VK_RIGHT, .{ .alt = true });
            if (!eql(u8, ws.doc().name(), "LoopVectorize.h") or ws.doc().caret.pos != target) return error.WrongSymbolReplay;
            for (ws.tabs.items) |*tab| if (tab.dirty()) return error.ModifiedSource;
            std.debug.print("LLVM keyboard and mouse history through Function.cpp, SmallVector.h and LoopVectorize.h OK\n", .{});
            // A source archive is also a valid LLVM fixture. Only inspect
            // local Git when the checkout includes its own repository.
            const marker = try std.fs.path.join(app.allocator, &.{ layer.workingDirectory(), ".git" });
            defer app.allocator.free(marker);
            std.Io.Dir.cwd().access(app.process.io, marker, .{}) catch return app.command(.quit);
            try app.command(.git);
        },
        14 => {
            const panel = &layer.git;
            if (panel.loading()) return;
            if (panel.errorMessage()) |msg| {
                std.debug.print("Git: {s}\n", .{msg});
                return error.GitPanelFailure;
            }
            const repo = panel.status() orelse return;
            if (repo.history.len > 20 or (repo.head.len > 0 and (repo.history.len == 0 or !eql(u8, repo.history[0].oid, repo.head)))) return error.BadHistoryPage;
            if (panel.merge_open) return app.command(.quit);
            // Reading the snapshot can finish during the timer tick before
            // the panel's first painted frame has populated its hit map.
            const history = events.findTarget(s, .{ .git = .history }) orelse return;
            try events.click(s, history);
        },
        15 => {
            const panel = &layer.git;
            if (panel.loading()) return;
            const repo = panel.status() orelse return error.MissingGitStatus;
            if (panel.tab != .history or repo.history.len > 20 or panel.list_bounds.empty()) return error.BadHistoryTab;
            try shot(app, "git-llvm-history");
            std.debug.print("LLVM Git initial history {d} commits, more={} branch={s}\n", .{ repo.history.len, repo.history_more, repo.branch });
            try events.wheel(s, .{ .x = panel.list_bounds.x + 30, .y = panel.list_bounds.y + 25 }, -2400);
            if (panel.loadingHistory() != repo.history_more) return error.HistoryScrollMismatch;
            return app.command(.quit);
        },
        else => unreachable,
    }
    std.debug.print("LLVM window stage {d} OK after {d:.2} s\n", .{ stage, now - started });
    stage += 1;
    started = now;
    next = now + 0.25;
    app.desk.startAnimation(now, 0.5);
    app.desk.invalidate();
}

fn openGraph(app: *App, relative: []const u8, needle: []const u8) !void {
    const layer = app.layer;
    const file = try std.fs.path.join(app.allocator, &.{ layer.workingDirectory(), relative });
    defer app.allocator.free(file);
    try app.openFile(file);
    const doc = layer.ws.doc();
    doc.jump(std.mem.find(u8, doc.text(), needle) orelse return error.LlvmFixtureChanged);
}

fn checkFlow(app: *App, count: usize, name: []const u8) !void {
    const graph = app.layer.visuals.flow.graph;
    std.debug.print("LLVM {s}: {d} blocks, {d} edges, {d} unresolved\n", .{ app.layer.ws.doc().name(), graph.blocks.len, graph.edges.len, graph.missing });
    if (graph.blocks.len != count or graph.edges.len != count or graph.missing != 0 or graph.truncated) return error.RealControlFlow;
    try shot(app, name);
}

fn exerciseGraphs(app: *App) !void {
    const now = app.time();
    if (now < next) return;
    next = now + 0.05;
    const layer = app.layer;
    const ws = &layer.ws;
    const types = &layer.visuals.classes;
    const doc = ws.doc();
    if (doc.dirty()) return error.ModifiedSource;
    errdefer std.debug.print("LLVM graph stage {d}, file {s}\n", .{ stage, doc.name() });
    if (stage != 0 and now - started > 180) return error.LlvmGraphTimeout;
    switch (stage) {
        0 => {
            app.sound.enabled = false;
            layer.session.workspace = Scenarios.llvm_graph_state ++ "/layout.json";
            try app.command(.layout_graph);
            layer.view.reduced = true;
        },
        1 => {
            if (ws.scan != null or ws.files.names.records.len <= 4096) return;
            try openGraph(app, "llvm/test/DebugInfo/assignment-tracking/X86/diamond-1.ll", "br i1 %tobool");
        },
        2 => {
            try checkFlow(app, 4, "llvm-graph-ir");
            try openGraph(app, "llvm/test/DebugInfo/MIR/X86/livedebugvalues_basic_diamond.mir", "successors: %bb.1");
        },
        3 => {
            try checkFlow(app, 4, "llvm-graph-mir");
            try openGraph(app, "mlir/test/IR/visitors.mlir", "cf.cond_br %c, ^bb2, ^bb3");
        },
        4 => {
            try checkFlow(app, 8, "llvm-graph-mlir");
            try openGraph(app, "llvm/include/llvm/IR/Constant.h", "class Constant : public User");
        },
        5 => {
            if (types.stamp == null) return;
            const family = types.graph;
            if (!preview_checked and types.show_preview and family.nodes.len >= 4) {
                std.debug.print("LLVM adjacent class preview in {d:.2}s, {d} nodes\n", .{ now - started, family.nodes.len });
                preview_checked = true;
            }
            if (types.pending()) return;
            const total = if (types.directory.?.disk) |disk| disk.items.len else 0;
            std.debug.print("LLVM {d} files, {d} indexed C++ records in {d:.2}s, partial={}, {d} nodes, {d} edges\n", .{ ws.files.names.records.len, total, now - started, types.partial(), family.nodes.len, family.edges.len });
            if (family.nodes.len < 4 or !eql(u8, family.nodes[0].name, "Constant") or family.nodes[0].children == 0) {
                for (family.nodes) |node| std.debug.print("node {s}: {s} resolved={}\n", .{ node.name, node.path, node.kind != null });
                return error.RealClassFamily;
            }
            const user = for (family.nodes, 0..) |node, i| {
                if (node.kind != null and eql(u8, node.name, "User") and eql(u8, std.fs.path.basename(node.path), "User.h")) break i;
            } else return error.RealParent;
            for (family.edges) |edge| {
                const base = family.nodes[edge.base];
                if (edge.child == user and base.kind != null and eql(u8, base.name, "Value") and eql(u8, std.fs.path.basename(base.path), "Value.h")) break;
            } else return error.RealGrandparent;
            if (types.expanded != false or types.hidden == 0) return error.MissingCompactFamily;
            try shot(app, "llvm-graph-classes");
            try events.click(&app.desk.main, try events.target(&app.desk.main, .{ .graph_expand = true }));
        },
        6 => {
            if (types.expanded != true or types.hidden != 0 or types.graph.nodes.len <= 15) return error.NoExpandedFamily;
            try shot(app, "llvm-graph-expanded");
            try events.click(&app.desk.main, try events.target(&app.desk.main, .{ .graph_expand = false }));
        },
        7 => {
            if (types.expanded != false) return error.ExpandToggle;
            for (types.graph.nodes, 0..) |node, i| {
                if (eql(u8, node.name, "User")) {
                    try events.click(&app.desk.main, try events.target(&app.desk.main, .{ .graph_node = i }));
                    break;
                }
            } else return error.RealParent;
        },
        8 => {
            if (!eql(u8, doc.name(), "User.h") or !std.mem.startsWith(u8, doc.text()[doc.caret.pos..], "User : public Value")) return error.RealClassJump;
            if (types.pending() or types.current == null) return error.ReindexedAfterJump;
            try openGraph(app, "llvm/include/llvm/IR/Function.h", "getImportGUIDs() const;");
        },
        9, 10 => {
            if (layer.language.relation != null) return;
            const declaring = stage == 9;
            const file: []const u8 = if (declaring) "Function.h" else "Function.cpp";
            if (!eql(u8, doc.name(), file)) return;
            if (!std.mem.startsWith(u8, doc.text()[doc.caret.pos..], "getImportGUIDs() const")) return error.WrongGutterOverload;
            const row = doc.rowAt(doc.caret.pos);
            const symbol = doc.index.definitions.at(row) orelse return error.MissingGutterSymbol;
            if (!eql(u8, symbol.owner, "Function") or !eql(u8, symbol.name, "getImportGUIDs")) return error.WrongLlvmScope;
            if (declaring != (symbol.kind == .prototype)) return error.WrongArrow;
            const s = &app.desk.main;
            const p = try events.target(s, .{ .related = row });
            try shot(app, if (declaring) "llvm-gutter-header" else "llvm-gutter-body");
            try events.click(s, p);
        },
        11 => {
            if (layer.language.relation != null or eql(u8, doc.name(), "Function.cpp")) return;
            if (!eql(u8, doc.name(), "Function.h") or !std.mem.startsWith(u8, doc.text()[doc.caret.pos..], "getImportGUIDs() const;")) return error.WrongGutterDeclaration;
            for (ws.tabs.items) |*tab| if (tab.dirty()) return error.ModifiedSource;
            std.debug.print("LLVM graphs OK, Constant -> User -> Value, getImportGUIDs Function.h -> Function.cpp -> Function.h, source buffers clean\n", .{});
            if (app.process.environ_map.get("ZIDE_TEST_LLVM_LAYOUT") == null) return app.command(.quit);
            try openGraph(app, "llvm/include/llvm/ADT/StringRef.h", "StringRef {");
        },
        12 => {
            const s = &app.desk.main;
            try events.click(s, try events.target(s, .{ .graph_mode = .class_layout }));
        },
        13 => {
            if (layer.visuals.modes.active != .class_layout) return error.MissingClassLayout;
            const cache = &layer.visuals.memory;
            if (cache.failure) |err| {
                if (cache.value()) |v| std.debug.print("Clang diagnostic {s}\n", .{v.diagnostic});
                return err;
            }
            const v = cache.value() orelse return;
            std.debug.print("LLVM {s}: {d} bytes, alignment {d}, padding {d} bits, {d} rows, {s}\n", .{ v.name, v.size, v.alignment, v.padding, v.rows.len, v.target });
            if (!eql(u8, v.name, "StringRef") or v.rows.len != 2 or v.padding != 0 or v.size != 2 * v.alignment or
                !eql(u8, v.rows[0].name, "Data") or !eql(u8, v.rows[1].name, "Length") or v.rows[1].offset != v.alignment * 8) return error.LlvmRecordLayoutMismatch;
            try shot(app, "llvm-record-layout");
            return app.command(.quit);
        },
        else => unreachable,
    }
    stage += 1;
    started = now;
    next = now + 0.3;
    app.desk.startAnimation(now, 0.5);
    app.desk.invalidate();
}
