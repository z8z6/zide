//! Layer-local diagnostics. Live buffers take precedence over server reports
//! for closed files, then the background syntax scan of files on disk.
const std = @import("std");
const Workspace = @import("workspace.zig");
const Client = @import("../lsp/client.zig");
const Paths = @import("../workspace/path.zig");
const Scan = @import("problem_scan.zig");
const Model = @This();
const Doc = @import("document.zig");
const Build = @import("build_job.zig");
const Str = []const u8;
const A = std.mem.Allocator;
pub const Problem = Scan.Problem;
const Report = struct {
    arena: std.heap.ArenaAllocator.State,
    entries: []const Problem,

    fn deinit(self: Report, a: A) void {
        var arena = self.arena.promote(a);
        arena.deinit();
    }
};
const Stamp = struct {
    uid: u64,
    revision: u64,
    saved: u64,
    generation: u64,
    len: usize,
    ready: bool,
    valid: bool,

    fn of(doc: *const Doc) Stamp {
        return .{
            .uid = doc.uid,
            .revision = doc.revision,
            .saved = doc.saved_revision,
            .generation = doc.index.issue_generation,
            .len = doc.index.issues.items.len,
            .ready = doc.index.diagnostics_ready,
            .valid = doc.index.revision == doc.revision,
        };
    }
};

reports: std.HashMapUnmanaged(Str, Report, Paths.Context, std.hash_map.default_max_load_percentage) = .empty,
scanner: ?*Scan = null,
disk: ?*Scan = null,
pending: std.ArrayList(usize) = .empty,
tree: ?u64 = null,
checking: bool = false,
incomplete: bool = false,
refresh: bool = true,
dirty: bool = true,
stamps: [Workspace.max_documents]Stamp = undefined,
count: usize = 0,
generation: u64 = 0,
build_generation: u64 = 0,
// Hit targets can outlive a language reply or file tree. A rendered snapshot
// owns its text until the next layout and never references a freed buffer.
view: std.heap.ArenaAllocator.State = .{},
items: []const Problem = &.{},

pub fn deinit(self: *Model, a: A) void {
    self.pending.deinit(a);
    if (self.scanner) |job| job.destroy();
    if (self.disk) |job| job.destroy();
    var reports = self.reports.valueIterator();
    while (reports.next()) |report| report.deinit(a);
    self.reports.deinit(a);
    var view = self.view.promote(a);
    view.deinit();
}

pub fn publish(self: *Model, ws: *const Workspace, path: Str, list: []const Client.Diagnostic) !void {
    if (ws.folders.owner(path) == null) return;
    const a = ws.allocator;
    const context = ws.folders.context;
    if (list.len == 0) {
        if (self.reports.fetchRemoveContext(path, context)) |old| {
            old.value.deinit(a);
            self.dirty = true;
        }
        return;
    }
    if (self.reports.getContext(path, context)) |old| {
        if (old.entries.len == list.len) {
            for (old.entries, list) |entry, d| {
                if (entry.row != d.start.line or entry.col != d.start.character or
                    entry.severity != Problem.level(d.severity) or !std.mem.eql(u8, entry.message, d.message)) break;
            } else return;
        }
    }
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const owned = arena.allocator();
    const name = try owned.dupe(u8, path);
    const entries = try owned.alloc(Problem, list.len);
    for (entries, list) |*item, d| item.* = .{
        .path = name,
        .message = try owned.dupe(u8, d.message),
        .row = d.start.line,
        .col = d.start.character,
        .unit = .utf16,
        .severity = Problem.level(d.severity),
    };
    const slot = try self.reports.getOrPutContext(a, name, context);
    if (slot.found_existing) slot.value_ptr.deinit(a);
    slot.key_ptr.* = name;
    slot.value_ptr.* = .{ .arena = arena.state, .entries = entries };
    self.dirty = true;
}

/// A saved file may be closed before the server has replied. Never let a
/// report from the previous contents take over when its live buffer goes away.
pub fn saved(self: *Model, ws: *const Workspace, doc: *const Doc) !void {
    if (!doc.isText() or doc.untitled) return;
    try self.publish(ws, doc.path, &.{});
    if (self.tree != ws.tree_version or self.refresh or !Scan.supported(@import("../languages/registry.zig").Language.detect(doc.path))) return;
    const id = ws.findEntry(doc.path) orelse return;
    if (std.mem.findScalar(usize, self.pending.items, id) == null) try self.pending.append(ws.allocator, id);
}

pub fn poll(self: *Model, ws: *Workspace) !bool {
    var repaint = false;
    if (self.tree != ws.tree_version) {
        self.tree = ws.tree_version;
        self.pending.clearRetainingCapacity();
        self.refresh = true;
        self.incomplete = false;
        self.dirty = true;
        // Wait for the final tree before dropping reports. A partial index
        // still lacks files from the later roots of a workspace.
        if (ws.scan == null and !ws.files.truncated) {
            var it = self.reports.iterator();
            while (it.next()) |report| {
                const path = report.key_ptr.*;
                if (ws.findEntry(path) == null and ws.findTab(path) == null) {
                    const old = report.value_ptr.*;
                    self.reports.removeByPtr(report.key_ptr);
                    old.deinit(ws.allocator);
                }
            }
        }
        if (self.scanner) |job| {
            if (job.future == null) {
                job.destroy();
                self.scanner = null;
            } else job.stop.store(true, .release);
        }
        if (self.disk) |job| job.destroy();
        self.disk = null;
    }
    if (self.scanner) |job| {
        if (job.future == null) {
            try job.collect(ws);
            return false;
        }
        if (!job.done.load(.acquire)) return false;
        self.scanner = null;
        job.finish() catch |err| {
            job.destroy();
            return err;
        };
        if (job.stop.load(.acquire)) {
            job.destroy();
        } else {
            if (self.disk) |old| old.destroy();
            self.incomplete = self.incomplete or job.incomplete;
            self.disk = job;
            self.dirty = true;
        }
        repaint = true;
    }
    if ((self.refresh or self.pending.items.len != 0) and ws.scan == null and ws.remote() == null) {
        self.scanner = try Scan.start(ws, if (self.refresh) null else self.disk, self.pending.items);
        self.refresh = false;
        self.pending.clearRetainingCapacity();
        repaint = true;
    }
    return repaint;
}

fn changed(self: *const Model, ws: *const Workspace) bool {
    if (self.dirty or self.count != ws.tabs.items.len) return true;
    for (ws.tabs.items, 0..) |*doc, i| if (!std.meta.eql(self.stamps[i], Stamp.of(doc))) return true;
    return false;
}

fn before(_: void, left: Problem, right: Problem) bool {
    if (!std.mem.eql(u8, left.path, right.path)) {
        const order = std.ascii.orderIgnoreCase(left.path, right.path);
        if (order == .eq) return std.mem.lessThan(u8, left.path, right.path);
        return order == .lt;
    }
    if (left.row != right.row) return left.row < right.row;
    if (left.col != right.col) return left.col < right.col;
    return @backingInt(left.severity) < @backingInt(right.severity);
}

fn append(a: A, rows: *std.ArrayList(Problem), item: Problem, path: Str) !void {
    var copy = item;
    copy.path = path;
    copy.message = try a.dupe(u8, item.message);
    try rows.append(a, copy);
}

fn covered(ws: *const Workspace, path: Str) bool {
    const i = ws.findTab(path) orelse return false;
    const doc = &ws.tabs.items[i];
    return doc.dirty() or (doc.index.revision == doc.revision and
        (doc.index.diagnostics_ready or doc.index.issues.items.len != 0 or !doc.index.lang.usesServer()));
}

fn appendBuild(a: A, rows: *std.ArrayList(Problem), ws: *Workspace, build: *const Build) !void {
    for (build.diagnostics.links.items) |link| {
        if (!link.current or !link.inProject(ws)) continue;
        if (ws.findTab(link.issue.path)) |tab| if (ws.tabs.items[tab].dirty()) continue;
        var item = link.issue;
        item.path = try a.dupe(u8, item.path);
        var message: std.ArrayList(u8) = .empty;
        try message.appendSlice(a, item.message);
        for (build.lines.items[link.line + 1 .. link.end]) |row| {
            try message.append(a, '\n');
            try message.appendSlice(a, row);
        }
        item.message = message.items;
        try rows.append(a, item);
    }
}

pub fn sync(self: *Model, ws: *Workspace, build: ?*const Build) !void {
    const generation = if (build) |job| job.diagnostics.generation else 0;
    if (self.build_generation == generation and !self.changed(ws)) return;
    var arena = std.heap.ArenaAllocator.init(ws.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    var rows: std.ArrayList(Problem) = .empty;
    for (ws.tabs.items) |*doc| {
        if (doc.start_page or !doc.isText() or doc.index.revision != doc.revision or doc.index.issues.items.len == 0) continue;
        if (!doc.untitled and ws.folders.owner(doc.path) == null) continue;
        const path = try a.dupe(u8, doc.path);
        for (0..doc.index.issues.items.len) |i| try append(a, &rows, Problem.fromIndex(doc, i), path);
    }
    var reports = self.reports.iterator();
    while (reports.next()) |report| {
        const name = report.key_ptr.*;
        if (ws.folders.owner(name) == null or covered(ws, name)) continue;
        const path = try a.dupe(u8, name);
        for (report.value_ptr.entries) |item| try append(a, &rows, item, path);
    }
    if (self.disk) |disk| {
        var last: Str = "";
        for (disk.items.items) |item| {
            if (self.tree != ws.tree_version) break;
            if (covered(ws, item.path) or self.reports.containsContext(item.path, ws.folders.context)) continue;
            if (!std.mem.eql(u8, item.path, last)) last = try a.dupe(u8, item.path);
            try append(a, &rows, item, last);
        }
    }
    if (build) |job| try appendBuild(a, &rows, ws, job);
    std.mem.sort(Problem, rows.items, {}, before);
    var count: usize = 0;
    for (rows.items) |item| {
        if (count != 0) {
            const last = rows.items[count - 1];
            if (item.row == last.row and item.col == last.col and item.severity == last.severity and
                ws.folders.equal(item.path, last.path) and std.mem.eql(u8, item.message, last.message)) continue;
        }
        rows.items[count] = item;
        count += 1;
    }
    var old = self.view.promote(ws.allocator);
    old.deinit();
    self.view = arena.state;
    self.items = rows.items[0..count];
    self.build_generation = generation;
    self.dirty = false;
    self.generation +%= 1;
    self.count = ws.tabs.items.len;
    for (ws.tabs.items, 0..) |*doc, i| self.stamps[i] = Stamp.of(doc);
}

pub fn at(self: *const Model, index: usize) ?Problem {
    return if (index < self.items.len) self.items[index] else null;
}

fn settleForTest(self: *Model, ws: *Workspace) !void {
    for (0..500) |_| {
        _ = try ws.indexNext();
        _ = try self.poll(ws);
        if (self.scanner == null and !self.refresh and self.pending.items.len == 0) {
            try self.sync(ws, null);
            return;
        }
        try ws.io.sleep(.fromMilliseconds(2), .awake);
    }
    return error.ProjectScanTimeout;
}

test "start page scans both roots and a save followed by an immediate close retires the previous report" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "a");
    try tmp.dir.createDirPath(t.io, "b");
    for ([_]Str{ "a/test.zig", "b/test.zig" }) |path| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = "pub fn main() void {\n" });
    }
    const first = try tmp.dir.realPathFileAlloc(t.io, "a", a);
    defer a.free(first);
    const second = try tmp.dir.realPathFileAlloc(t.io, "b", a);
    defer a.free(second);
    var ws = try Workspace.fromPaths(a, t.io, &.{ first, second });
    defer ws.deinit();
    var model = Model{};
    defer model.deinit(a);
    try model.settleForTest(&ws);
    try t.expect(ws.doc().start_page);
    try t.expectEqual(2, model.items.len);
    const file = try a.dupe(u8, model.items[0].path);
    defer a.free(file);
    try ws.open(file);
    try ws.update();
    try model.sync(&ws, null);
    try t.expectEqual(2, model.items.len);
    try t.expectEqual(ws.doc().uid, model.items[0].uid.?);
    const doc = ws.doc();
    try doc.replace(.{ .start = 0, .end = doc.text().len }, "pub fn main() void {}\n", null);
    try doc.save(t.io, file, false);
    try model.saved(&ws, doc);
    try ws.close(ws.active);
    try model.settleForTest(&ws);
    try t.expectEqual(1, model.items.len);
    try t.expectEqual(1, ws.folders.owner(model.items[0].path).?);
    try t.expect(ws.doc().start_page);
}

test "closed LSP reports are owned, replaced per file and cleared without mutating a rendered row" {
    const t = std.testing;
    const a = t.allocator;
    var ws = Workspace{ .allocator = a, .io = t.io, .folders = .{ .paths = &.{"E:/workspace"} } };
    defer ws.deinit();
    var model = Model{};
    defer model.deinit(a);
    const name = "E:/workspace/src/main.cpp";
    const pos: @FieldType(Client.Diagnostic, "start") = .{ .line = 4, .character = 12 };
    var message = "échec\r\n   ^".*;
    const report = [_]Client.Diagnostic{.{ .start = pos, .end = pos, .severity = 1, .message = &message }};
    try model.publish(&ws, "E:/workspace-copy/main.cpp", &report);
    try model.publish(&ws, name, &report);
    try model.sync(&ws, null);
    const generation = model.generation;
    try model.publish(&ws, name, &report);
    try model.sync(&ws, null);
    try t.expectEqual(generation, model.generation);
    try t.expectEqual(1, model.items.len);
    message[0] = 'x';
    try model.publish(&ws, name, &.{});
    try t.expectEqualStrings("échec\r\n   ^", model.at(0).?.message);
    try model.sync(&ws, null);
    try t.expect(model.at(0) == null);
}

test "compiler reports and excerpts follow their project file, save and output clear" {
    const t = std.testing;
    const a = t.allocator;
    var ws = Workspace{ .allocator = a, .io = t.io, .folders = .{ .paths = &.{"E:/workspace"} } };
    defer ws.deinit();
    try ws.adopt(try Doc.init(a, "E:/workspace/src/main.zig", "const a = 0;\n"));
    var model = Model{};
    defer model.deinit(a);
    var build = Build{ .allocator = a, .io = t.io };
    defer build.deinit();
    build.diagnostics.cwd = try a.dupe(u8, "E:/workspace");
    try build.log("src/main.zig:1:7: error: unused variable");
    try build.log("    const a = 0;");
    try build.log("          ^");
    try build.log("../other/foo.cpp:2:4: warning: outside the project");
    try model.sync(&ws, &build);
    try t.expectEqual(1, model.items.len);
    try t.expectEqualStrings("error: unused variable\n    const a = 0;\n          ^", model.items[0].message);
    try t.expectEqual(6, build.diagnostics.at(&ws, 2).?.col);
    try t.expect(build.diagnostics.at(&ws, 3) == null);
    build.diagnostics.invalidate(&ws, ws.doc().path);
    try model.sync(&ws, &build);
    try t.expectEqual(0, model.items.len);
    try build.log("src/main.zig(1,9): error C1000: test");
    try model.sync(&ws, &build);
    try t.expectEqual(8, model.items[0].col);
    build.clear();
    try model.sync(&ws, &build);
    try t.expectEqual(0, model.items.len);
}
