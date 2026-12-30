//! CPU-only complement to bench-editor. Keep the workload deterministic and
//! count successful calls to the document allocator, not OS-wide heap usage.
const std = @import("std");
const Doc = @import("editor/document.zig");
const Analysis = @import("editor/analysis.zig");
const Counter = std.testing.FailingAllocator;
const Memory = @import("zide_ui").Memory;
const source = "// typing\n" ++ @embedFile("bench-unicode");
const Sample = struct {
    since: std.Io.Timestamp,
    allocations: usize,
    resized: usize,
    bytes: usize,

    fn start(io: std.Io, a: *const Counter) Sample {
        return .{
            .since = std.Io.Clock.awake.now(io),
            .allocations = a.allocations,
            .resized = a.resize_index,
            .bytes = a.allocated_bytes,
        };
    }

    fn report(self: Sample, io: std.Io, a: *const Counter, name: []const u8, count: usize) void {
        const ns = self.since.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
        std.debug.print("EDIT {s} count={d} ns/op={d} allocs={d} resizes={d} requested={d} live={d}\n", .{
            name,
            count,
            @divTrunc(ns, count),
            a.allocations - self.allocations,
            a.resize_index - self.resized,
            a.allocated_bytes - self.bytes,
            a.allocated_bytes - a.freed_bytes,
        });
    }
};

fn typePair(doc: *Doc, reflow: bool) !void {
    try doc.insert("中");
    if (reflow) try doc.reflow(100);
    try doc.erase(false, false);
    if (reflow) try doc.reflow(100);
}

fn bench(io: std.Io, counter: *Counter, a: std.mem.Allocator) !void {
    {
        var small = try Doc.init(a, "input.txt", "");
        defer small.deinit();
        // Include sustained typing once the bounded undo history wraps.
        for (0..1100) |_| try typePair(&small, false);
        const typing = Sample.start(io, counter);
        for (0..10_000) |_| try typePair(&small, false);
        typing.report(io, counter, "history", 20_000);
        if (small.text().len != 0) return error.BadEdit;
    }
    const opening = Sample.start(io, counter);
    var doc = try Doc.init(a, "unicode.zig", source);
    defer doc.deinit();
    doc.zig_preview.enabled = true;
    try doc.reflow(100);
    opening.report(io, counter, "open+index", 1);
    doc.move(3, false);
    for (0..8) |_| try typePair(&doc, true);
    const editing = Sample.start(io, counter);
    for (0..100) |_| try typePair(&doc, true);
    editing.report(io, counter, "edit+reflow", 200);
    if (!std.mem.eql(u8, source, doc.text()) or doc.index.revision != doc.revision) return error.BadReflow;
    try doc.index.update(&doc);
    try doc.reflow(100);
    const scrolling = Sample.start(io, counter);
    var check: usize = 0;
    const rows = doc.visibleLines();
    for (0..1000) |frame| {
        try doc.reflow(100);
        const first = frame % @max(1, rows -| 48);
        for (first..@min(first + 48, rows)) |row| check +%= doc.wrapping.line(&doc, row).end;
    }
    scrolling.report(io, counter, "viewport-48", 1000);
    std.mem.doNotOptimizeAway(check);
}

// Optional inputs are read once and edited in memory. Use a word around
// the middle so the unchanged prefix and suffix both participate.
fn benchFile(init: std.process.Init, counter: *Counter, a: std.mem.Allocator, path: []const u8) !void {
    const raw = try std.Io.Dir.cwd().readFileAlloc(init.io, path, init.gpa, .limited(Doc.max_bytes));
    defer init.gpa.free(raw);
    // Each mode gets identical initial capacity, undo history and warmup.
    inline for (std.enums.values(Mode)) |mode| try measureFile(init, counter, a, path, raw, mode);
}

const Mode = enum { foreground, minimap, complete };

fn afterEdit(doc: *Doc, comptime mode: Mode) !void {
    if (mode == .complete) try doc.index.update(doc);
    try doc.reflow(100);
    if (mode == .minimap) {
        const items = try doc.wrapping.minimap.rectangles(doc, 97, 1000);
        std.mem.doNotOptimizeAway(items.len);
    }
}

fn measureFile(init: std.process.Init, counter: *Counter, a: std.mem.Allocator, path: []const u8, raw: []const u8, comptime mode: Mode) !void {
    const opening = Sample.start(init.io, counter);
    var doc = try Doc.init(a, path, raw);
    defer doc.deinit();
    doc.zig_preview.enabled = true;
    try doc.reflow(100);
    if (mode == .foreground) opening.report(init.io, counter, "file-open", 1);
    const bytes = doc.text();
    var pos = bytes.len / 2;
    while (pos < bytes.len and !std.ascii.isAlphabetic(bytes[pos])) pos += 1;
    doc.move(pos, false);
    if (mode == .foreground) std.debug.print("FILE {s} lines={d} row={d}\n", .{ doc.name(), doc.lineCount(), doc.rowAt(pos) + 1 });
    const original = try init.gpa.dupe(u8, doc.text());
    defer init.gpa.free(original);
    var sample: Sample = undefined;
    var rescanned: usize = 0;
    for (0..108) |i| {
        if (i == 8) sample = Sample.start(init.io, counter);
        try doc.insert("x");
        try afterEdit(&doc, mode);
        if (i >= 8) rescanned += doc.index.scanned_rows;
        try doc.erase(false, false);
        try afterEdit(&doc, mode);
        if (i >= 8) rescanned += doc.index.scanned_rows;
    }
    sample.report(init.io, counter, switch (mode) {
        .foreground => "file-edit+reflow",
        .minimap => "file-edit+minimap",
        .complete => "file-edit+complete",
    }, 200);
    if (!std.mem.eql(u8, original, doc.text()) or doc.index.revision != doc.revision) return error.BadReflow;
    if (mode == .complete and doc.index.pending) return error.MissingAnalysis;
    if (mode != .foreground) return;
    std.debug.print("ROWS rescanned={d} edits=200\n", .{rescanned});

    // A burst coalesces into one job. Advance the scheduling clock without
    // sleeping, then include capture, dispatch, join and final projection.
    // Do not read the non-atomic allocation counter until the worker exits.
    if (doc.index.pending) {
        var analyzer: Analysis = .{};
        defer analyzer.deinit(init.io);
        const tabs: []Doc = (&doc)[0..1];
        _ = try analyzer.poll(init.io, tabs, 0, 0);
        const settled = Sample.start(init.io, counter);
        _ = try analyzer.poll(init.io, tabs, 0, Analysis.settle_ms);
        const dispatched = std.Io.Clock.awake.now(init.io);
        _ = try analyzer.finish(init.io, tabs);
        try doc.reflow(100);
        settled.report(init.io, counter, "file-settle", 1);
        std.debug.print("DISPATCH ns={d} delay_ms={d}\n", .{ settled.since.durationTo(dispatched).toNanoseconds(), Analysis.settle_ms });
        if (doc.index.pending or doc.index.revision != doc.revision) return error.MissingAnalysis;
    }
}

pub fn main(init: std.process.Init) !void {
    var counter = Counter.init(init.gpa, .{});
    var manager: Memory = undefined;
    manager.init(counter.allocator(), .initFill(std.math.maxInt(usize)));
    const a = manager.allocator(.document);
    try bench(init.io, &counter, a);
    try manager.checkEmpty();
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    for (args[1..]) |path| {
        try benchFile(init, &counter, a, path);
        try manager.checkEmpty();
    }
    if (counter.allocated_bytes != counter.freed_bytes) return error.OutstandingDocumentBytes;
}
