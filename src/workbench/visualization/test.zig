const std = @import("std");
const t = std.testing;
const Doc = @import("../../editor/document.zig");
const Cache = @import("flow_cache.zig");
const Flow = @import("../../editor/flow/blocks.zig");

fn sync(cache: *Cache, doc: *Doc) !void {
    try doc.index.update(doc);
    try cache.update(t.allocator, doc, doc.uid);
}

fn edge(g: Flow.Graph, i: usize, from: usize, to: usize, kind: Flow.Branch) !void {
    try t.expect(i < g.edges.len);
    try t.expectEqual(from, g.edges[i].from);
    try t.expectEqual(to, g.edges[i].to);
    try t.expectEqual(kind, g.edges[i].kind);
}

test "LLVM IR: a quoted function, PHI, conditional and self loop, choose by caret and refresh after edit" {
    const text =
        \\declare void @nothing()
        \\define { i32, i32 } @"two words"(
        \\    i1 %cond) {
        \\  ; fake: br label %bogus
        \\  br label %"loop top"
        \\"loop top":
        \\  %x = phi i32 [ 1, %0 ], [ 2, %"loop top" ]
        \\  br i1 %cond, label %"loop top", label %3
        \\3: ret { i32, i32 } zeroinitializer
        \\}
        \\define void @second() {
        \\entry: br label %3
        \\3: ret void
        \\}
    ;
    var doc = try Doc.init(t.allocator, "flow.LL", text);
    defer doc.deinit();
    var cache: Cache = .{};
    defer cache.deinit(t.allocator);
    try sync(&cache, &doc);
    try t.expectEqual(2, cache.regions.items.len);
    try t.expectEqualStrings("@\"two words\"", cache.regions.items[0].label(&doc));
    const g = cache.graph;
    try t.expectEqual(3, g.blocks.len);
    try t.expectEqual(3, g.edges.len);
    try t.expectEqual(0, g.missing);
    try edge(g, 0, 0, 1, .direct);
    try edge(g, 1, 1, 1, .on_true);
    try edge(g, 2, 1, 2, .on_false);
    try t.expectEqualStrings("\"loop top\"", g.blocks[1].title(&doc));
    try t.expectEqual(7, doc.rowAt(g.blocks[1].target(true)));
    doc.move(g.blocks[1].at, false);
    try sync(&cache, &doc);
    try t.expectEqual(g.blocks.ptr, cache.graph.blocks.ptr);
    try t.expectEqual(1, cache.graph.active(doc.caret.pos).?);
    doc.move(cache.neighbor(true).?, false);
    try sync(&cache, &doc);
    try t.expectEqual(1, cache.current.?);
    try t.expectEqual(2, cache.graph.blocks.len);
    try edge(cache.graph, 0, 0, 1, .direct);
    try t.expect(cache.neighbor(true) == null);
    try t.expectEqual(cache.regions.items[0].start, cache.neighbor(false).?);
    doc.move(doc.startOf(12), false);
    try doc.insert("4: ret void\n");
    try sync(&cache, &doc);
    try t.expectEqual(3, cache.graph.blocks.len);
    try edge(cache.graph, 0, 0, 2, .direct);
}

test "LLVM IR: multiline switch, invoke, indirect branch, exit and missing destinations" {
    const text =
        \\define void @walk(i32 %n) {
        \\entry:
        \\  switch i32 %n, label %exit [
        \\    i32 0, label %do
        \\    i32 1, label %skip
        \\  ]
        \\do:
        \\  %val = invoke i32 @callee()
        \\    to label %exit unwind label %catch
        \\skip:
        \\  indirectbr ptr %address, [label %exit, label %unknown]
        \\catch:
        \\  unreachable
        \\exit:
        \\  ret void
        \\}
    ;
    var doc = try Doc.init(t.allocator, "file.ll", text);
    defer doc.deinit();
    var cache: Cache = .{};
    defer cache.deinit(t.allocator);
    try sync(&cache, &doc);
    const g = cache.graph;
    try t.expectEqual(5, g.blocks.len);
    try t.expectEqual(6, g.edges.len);
    try t.expectEqual(1, g.missing);
    try edge(g, 0, 0, 4, .fallback);
    try edge(g, 1, 0, 1, .case);
    try edge(g, 2, 0, 2, .case);
    try edge(g, 3, 1, 4, .normal);
    try edge(g, 4, 1, 3, .unwind);
    try edge(g, 5, 2, 4, .direct);
    try t.expectEqual(0, g.blocks[3].outgoing);
}

test "MIR: machine bodies only, explicit weighted successors, suffixed names, PHI and inferred fallthrough" {
    const text =
        \\--- |
        \\  define void @fake() { ret void }
        \\...
        \\---
        \\name: first
        \\body: |
        \\  bb.0.entry (align 8):
        \\    successors: %bb.1(0x40000000), %bb.2.no(0x40000000)
        \\    JCC_1 %bb.2, 4, implicit killed $eflags
        \\  bb.1.yes:
        \\    JMP_1 %bb.3
        \\  bb.2:
        \\    %0:gr32 = COPY $eax
        \\  bb.3.exit:
        \\    %1:gr32 = PHI %0, %bb.1, %0, %bb.2
        \\    RET64 $eax
        \\  bb.4:
        \\    successors:
        \\  bb.5:
        \\    RET 0
        \\...
        \\---
        \\name: second
        \\body: |
        \\  bb.0:
        \\    G_BRCOND %0, %bb.2
        \\  bb.1:
        \\    G_BR %bb.0.entry
        \\  bb.2:
        \\    RET 0
        \\...
    ;
    var doc = try Doc.init(t.allocator, "machine.mir", text);
    defer doc.deinit();
    var cache: Cache = .{};
    defer cache.deinit(t.allocator);
    try sync(&cache, &doc);
    const g = cache.graph;
    try t.expectEqual(2, cache.regions.items.len);
    try t.expectEqual(6, g.blocks.len);
    try t.expectEqual(4, g.edges.len);
    try edge(g, 0, 0, 1, .direct);
    try edge(g, 1, 0, 2, .direct);
    try edge(g, 2, 1, 3, .inferred);
    try edge(g, 3, 2, 3, .fallthrough);
    try t.expectEqual(0, g.blocks[3].outgoing);
    try t.expectEqual(0, g.blocks[4].outgoing);
    doc.move(cache.neighbor(true).?, false);
    try sync(&cache, &doc);
    try t.expectEqual(3, cache.graph.edges.len);
    try edge(cache.graph, 0, 0, 2, .inferred);
    try edge(cache.graph, 1, 0, 1, .fallthrough);
    try edge(cache.graph, 2, 1, 0, .inferred);
}

test "MLIR: implicit entry, block arguments, generic successors, nested shadowing and multi-line function attributes" {
    const text =
        \\module {
        \\  func.func private @extern(i32)
        \\  func.func @main(%ok: i1) attributes {
        \\     test.note = "cf.br ^wrong"
        \\  } {
        \\    cf.cond_br %ok, ^left, ^right  // ^ignored
        \\  ^left:
        \\    %v = scf.execute_region -> i32 {
        \\      cf.br ^right
        \\    ^right:
        \\      scf.yield %c1 : i32
        \\    }
        \\    cf.br ^exit(%v : i32)
        \\  ^right:
        \\    "custom.br"()[^exit] : () -> ()
        \\  ^exit(%x: i32):
        \\    return
        \\  }
        \\  llvm.func @end() {
        \\    llvm.return
        \\  }
        \\}
    ;
    var doc = try Doc.init(t.allocator, "graph.mlir", text);
    defer doc.deinit();
    var cache: Cache = .{};
    defer cache.deinit(t.allocator);
    try sync(&cache, &doc);
    try t.expectEqual(3, cache.regions.items.len);
    const g = cache.graph;
    try t.expectEqual(4, g.blocks.len);
    try t.expectEqual(4, g.edges.len);
    try t.expectEqual(0, g.missing);
    try edge(g, 0, 0, 1, .on_true);
    try edge(g, 1, 0, 2, .on_false);
    try edge(g, 2, 1, 3, .direct);
    try edge(g, 3, 2, 3, .direct);
    try t.expectEqual(12, doc.rowAt(g.blocks[1].target(true)));
    doc.move(doc.startOf(9), false);
    try sync(&cache, &doc);
    try t.expectEqual(1, cache.current.?);
    try t.expectEqual(2, cache.graph.blocks.len);
    try edge(cache.graph, 0, 0, 1, .direct);
    doc.move(doc.startOf(12), false);
    try sync(&cache, &doc);
    try t.expectEqual(0, cache.current.?);
    doc.move(doc.startOf(18), false);
    try sync(&cache, &doc);
    try t.expectEqual(2, cache.current.?);
    try t.expectEqual(1, cache.graph.blocks.len);
}

test "IR with no body has no fake CFG, and incomplete definitions remain navigable" {
    var doc = try Doc.init(t.allocator, "live.ll", "declare void @f()\n; define @bogus() { label %x }\n");
    defer doc.deinit();
    var cache: Cache = .{};
    defer cache.deinit(t.allocator);
    try sync(&cache, &doc);
    try t.expectEqual(0, cache.graph.blocks.len);
    doc.move(doc.text().len, false);
    try doc.insert("define void @run() {\nentry: br label %missing\n");
    try sync(&cache, &doc);
    try t.expectEqual(1, cache.graph.blocks.len);
    try t.expectEqual(1, cache.graph.missing);
    try t.expectEqual(0, cache.graph.edges.len);
}
