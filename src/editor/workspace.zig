const std = @import("std");
const Doc = @import("document.zig");
const Memory = @import("zide_ui").Memory;
const Language = @import("../languages/registry.zig").Language;
pub const max_documents = 128;
const FileIndex = @import("file_index.zig");
const FileScan = @import("../index/worker.zig");
const Backend = @import("../workspace/backend.zig").Backend;
pub const Remote = @import("../workspace/remote.zig");
const Workspace = @This();
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
pub const Folders = @import("folders.zig");
pub const Bookmarks = @import("bookmarks.zig");
pub const Entry = FileIndex.Entry;

allocator: Allocator,
io: std.Io,
folders: Folders = .{},
files: FileIndex = .{},
scan: ?*FileScan = null,
analysis: @import("analysis.zig") = .{},
tree_version: u64 = 0,
matching: @import("../matching.zig") = .{},
/// Optional startup cache for a single externally managed source tree.
/// Both absolute paths belong to the process arena, not a mutable folder list.
cache_override: ?struct { root: []const u8, dir: []const u8 } = null,
tabs: std.ArrayList(Doc) = .empty,
bookmarks: Bookmarks = .{},
active: usize = 0,
/// A requested file can fail before the window can display a notification.
initial_issue: ?error{UnsupportedFileFormat} = null,
counter: usize = 0,
next_uid: u64 = 1,
backend: Backend = .local,

pub fn remote(self: *const Workspace) ?*Remote {
    return self.backend.connection();
}

pub fn connect(a: Allocator, io: std.Io, connection: @import("../remote/ssh.zig").Connection) !Workspace {
    const p = connection.profile;
    const root = p.workspace orelse return error.MissingRemoteRoot;
    const key = if (p.wsl)
        try std.fmt.allocPrint(a, "wsl://{s}{s}", .{ p.host, root })
    else
        try std.fmt.allocPrint(a, "ssh://{s}@{s}:{d}/{s}/{s}", .{ p.user orelse "", p.host, p.port orelse 0, p.name, root });
    defer a.free(key);
    var self = Workspace{ .allocator = a, .io = io, .folders = try Folders.remote(a, root, p.name, key, p.platform == .linux) };
    errdefer self.deinit();
    self.backend = .{ .remote = try Remote.create(a, io, connection) };
    try self.startPage();
    return self;
}

pub fn init(process: std.process.Init, config: ?[]const u8) !Workspace {
    const tmp = process.arena.allocator();
    const args = try process.minimal.args.toSlice(tmp);
    const io = process.io;
    if (args.len == 2) if (process.environ_map.get("ZIDE_PROJECT_CACHE")) |cache| {
        const root = try Dir.cwd().realPathFileAlloc(io, args[1], tmp);
        if ((try Dir.cwd().statFile(io, root, .{})).kind == .directory) {
            const base = try std.fs.path.resolveAlloc(tmp, &.{ try std.process.currentPathAlloc(io, tmp), cache });
            return initWithCache(process.gpa, io, try Folders.open(process.gpa, io, &.{root}), null, .{ .root = root, .dir = base });
        }
    };
    if (args.len > 2) return fromPaths(process.gpa, io, args[1..]);
    if (args.len > 1) return at(process, args[1]);
    if (try @import("last_workspace.zig").restore(process.gpa, io, config)) |last| return last;
    var folder: []const u8 = try std.process.currentPathAlloc(io, tmp);
    if (std.ascii.eqlIgnoreCase(std.fs.path.basename(folder), "bin") and
        std.ascii.eqlIgnoreCase(std.fs.path.basename(std.fs.path.dirname(folder) orelse ""), "zig-out"))
    {
        folder = std.fs.path.dirname(std.fs.path.dirname(folder).?) orelse folder;
    }
    return fromPaths(process.gpa, io, &.{folder});
}

pub fn at(process: std.process.Init, input: []const u8) !Workspace {
    const cwd = Dir.cwd();
    const path = try cwd.realPathFileAlloc(process.io, input, process.gpa);
    defer process.gpa.free(path);
    const stat = try cwd.statFile(process.io, path, .{});
    if (stat.kind == .directory) return fromPaths(process.gpa, process.io, &.{path});
    if (Folders.isManifest(path)) return fromFile(process.gpa, process.io, path);
    const dir = std.fs.path.dirname(path) orelse return error.InvalidPath;
    return initFolders(process.gpa, process.io, try Folders.open(process.gpa, process.io, &.{dir}), path);
}

pub fn fromPaths(a: Allocator, io: std.Io, paths: []const []const u8) !Workspace {
    return initFolders(a, io, try Folders.open(a, io, paths), null);
}
/// Open the starter file directly, even when it is nested under src/.
/// Its parent directory need not be the project root.
pub fn fromProject(a: Allocator, io: std.Io, root: []const u8, entry: []const u8) !Workspace {
    const initial = try std.fs.path.resolveAlloc(a, &.{ root, entry });
    defer a.free(initial);
    return initFolders(a, io, try Folders.open(a, io, &.{root}), initial);
}
pub fn fromFile(a: Allocator, io: std.Io, file: []const u8) !Workspace {
    return initFolders(a, io, try Folders.load(a, io, file), null);
}
pub fn sibling(self: *const Workspace) !Workspace {
    if (self.remote()) |r| return connect(self.allocator, self.io, r.connection);
    return initWithCache(self.allocator, self.io, try self.folders.clone(self.allocator), null, self.cache_override);
}
fn initFolders(a: Allocator, io: std.Io, folders: Folders, initial: ?[]const u8) !Workspace {
    return initWithCache(a, io, folders, initial, null);
}
pub fn cacheFor(self: *const Workspace, root: []const u8) ?[]const u8 {
    const cache = self.cache_override orelse return null;
    return if (self.folders.equal(cache.root, root)) cache.dir else null;
}
fn initWithCache(a: Allocator, io: std.Io, folders: Folders, initial: ?[]const u8, cache: @FieldType(Workspace, "cache_override")) !Workspace {
    var self: Workspace = .{ .allocator = a, .io = io, .folders = folders, .cache_override = cache };
    errdefer self.deinit();
    try self.refresh();
    if (initial) |path| {
        self.open(path) catch |err| switch (err) {
            error.UnsupportedFileFormat => self.initial_issue = error.UnsupportedFileFormat,
            else => return err,
        };
    }
    if (self.tabs.items.len == 0) try self.startPage();
    self.revealFile();
    return self;
}

pub fn deinit(self: *Workspace) void {
    self.analysis.deinit(self.io);
    if (self.scan) |scan| scan.destroy();
    self.backend.deinit();
    for (self.tabs.items) |*tab| tab.deinit();
    self.tabs.deinit(self.allocator);
    self.bookmarks.deinit(self.allocator);
    self.files.deinit(self.allocator);
    self.folders.deinit(self.allocator);
}
pub fn doc(self: *Workspace) *Doc {
    return &self.tabs.items[self.active];
}
/// Documents own their text, snapshots, decoded images, history and indexes.
/// Only the tab list and the project-wide index belong to the workspace.
pub fn documentAllocator(self: *const Workspace) Allocator {
    return Memory.select(self.allocator, .document);
}
pub fn update(self: *Workspace) !void {
    try self.doc().index.update(self.doc());
}
pub fn prepare(self: *Workspace) !void {
    try self.doc().index.prepare(self.doc());
}
pub fn pollAnalysis(self: *Workspace, now: u64) !bool {
    return self.analysis.poll(self.io, self.tabs.items, self.active, now);
}
pub fn activate(self: *Workspace, index: usize) void {
    if (self.active != index and self.active < self.tabs.items.len) self.doc().index.releaseScratch();
    self.active = index;
}
pub fn findTab(self: *const Workspace, path: []const u8) ?usize {
    for (self.tabs.items, 0..) |tab, i| {
        if (!tab.untitled and self.folders.equal(tab.path, path)) return i;
    }
    return null;
}

pub fn findUid(self: *const Workspace, uid: u64) ?usize {
    for (self.tabs.items, 0..) |tab, i| if (tab.uid == uid) return i;
    return null;
}

pub fn open(self: *Workspace, path: []const u8) !void {
    _ = try self.openAt(path, .start);
}

pub fn openAt(self: *Workspace, path: []const u8, location: Remote.Location) !bool {
    if (self.findTab(path)) |i| {
        if (location == .definition and self.folders.owner(path) == null)
            self.tabs.items[i].language_folder = self.languageFolder(self.doc());
        self.activate(i);
        return true;
    }
    if (self.tabs.items.len >= max_documents) return error.TooManyTabs;
    const tab = try self.backend.read(self.documentAllocator(), self.io, path, location, if (self.tabs.items.len > 0) self.doc() else null) orelse return false;
    try self.adopt(tab);
    return true;
}

pub fn adopt(self: *Workspace, doc_value: Doc) !void {
    var tab = doc_value;
    errdefer tab.deinit();
    if (self.tabs.items.len >= max_documents) return error.TooManyTabs;
    try self.tabs.ensureUnusedCapacity(self.allocator, 1);
    try Bookmarks.attach(self, &tab);
    const saving = if (self.remote()) |r| self.tabs.items.len != 0 and r.saving(self.doc().uid) else false;
    if (!saving and self.tabs.items.len == 1 and self.doc().untitled and !self.doc().pinned and
        self.doc().bookmarks.items.len == 0 and !self.doc().dirty() and self.doc().history.len == 0)
    {
        self.doc().deinit();
        self.tabs.clearRetainingCapacity();
    }
    if (self.tabs.items.len != 0 and !tab.untitled and self.folders.owner(tab.path) == null)
        tab.language_folder = self.languageFolder(self.doc());
    self.appendTab(tab);
}

fn appendTab(self: *Workspace, value: Doc) void {
    if (self.tabs.items.len == 1 and self.doc().start_page) {
        self.doc().deinit();
        self.tabs.clearRetainingCapacity();
    }
    self.tabs.appendAssumeCapacity(value);
    self.activate(self.tabs.items.len - 1);
    self.doc().uid = self.next_uid;
    self.next_uid += 1;
}

/// Keep a stable slot for the editor across all dock layouts. Unlike a
/// scratch document the start page never consumes an untitled filename.
fn startPage(self: *Workspace) !void {
    try self.tabs.ensureUnusedCapacity(self.allocator, 1);
    var page = try Doc.init(self.documentAllocator(), "", "");
    page.untitled = true;
    page.start_page = true;
    self.appendTab(page);
}

pub fn newDraft(self: *Workspace, comptime language: Language) !void {
    if (self.tabs.items.len >= max_documents) return error.TooManyTabs;
    var buf: [48]u8 = undefined;
    const suffix = comptime language.draftSuffix();
    const title = try std.fmt.bufPrint(&buf, "untitled-{d}" ++ suffix, .{self.counter + 1});
    try self.tabs.ensureUnusedCapacity(self.allocator, 1);
    var tab = try Doc.init(self.documentAllocator(), title, "");
    tab.untitled = true;
    self.appendTab(tab);
    self.counter += 1;
}

/// All views share the same ordered tabs. Closing the last document
/// leaves the start page at slot zero.
pub fn activeAfterClose(active: usize, removed: usize, old_len: usize) usize {
    if (active > removed) return active - 1;
    return @min(active, old_len -| 2);
}

/// Caller handles the save/discard decision before releasing a document.
pub fn close(self: *Workspace, index: usize) !void {
    if (self.tabs.items[index].start_page) return;
    try Bookmarks.detach(self, &self.tabs.items[index]);
    const next = activeAfterClose(self.active, index, self.tabs.items.len);
    if (self.tabs.items.len == 1) try self.startPage();
    var tab = self.tabs.orderedRemove(index);
    tab.deinit();
    self.activate(next);
}
pub fn relative(self: *const Workspace, path: []const u8) []const u8 {
    return self.folders.relative(path);
}
pub fn rootFor(self: *const Workspace, path: []const u8) []const u8 {
    return self.folders.paths[self.folders.owner(path) orelse 0];
}
/// SDKs and standard libraries participate in the caller's language session
/// without being added to the workspace, indexed or given a .zide directory.
fn languageFolder(self: *const Workspace, tab: *const Doc) usize {
    return self.folders.owner(tab.path) orelse tab.language_folder;
}
pub fn languageRoot(self: *const Workspace, tab: *const Doc) []const u8 {
    return self.folders.paths[self.languageFolder(tab)];
}
pub fn multiple(self: *const Workspace) bool {
    return self.folders.paths.len > 1;
}
pub fn addFolders(self: *Workspace, paths: []const []const u8) !void {
    if (self.remote() != null) return error.RemoteLayerOnly;
    try self.changeRoots(try self.folders.add(self.allocator, self.io, paths));
}
pub fn removeFolder(self: *Workspace, i: usize) !void {
    if (self.remote() != null) return error.RemoteLayerOnly;
    try self.changeRoots(try self.folders.remove(self.allocator, i));
}
fn changeRoots(self: *Workspace, folders: Folders) !void {
    var next = folders;
    errdefer next.deinit(self.allocator);
    try self.scanLocal(&next);
    for (self.tabs.items) |*tab| {
        tab.language_folder = next.index(self.languageRoot(tab)) orelse 0;
        tab.analysis_root_len = null;
    }
    self.folders.deinit(self.allocator);
    self.folders = next;
}
pub fn entries(self: *const Workspace) []const Entry {
    return self.files.entries();
}

/// Borrowed indices and expansion flags for the current directory tree.
pub fn mutableEntries(self: *Workspace) []Entry {
    return self.files.list.items;
}

pub fn findEntry(self: *const Workspace, path: []const u8) ?usize {
    return self.files.find(path);
}

pub fn revealFile(self: *Workspace) void {
    const id = self.findEntry(self.doc().path) orelse return;
    self.files.reveal(id);
}

pub fn refresh(self: *Workspace) !void {
    if (self.remote() != null) return self.backend.refresh(self.allocator, self.io, &self.folders, &self.files);
    try self.scanLocal(&self.folders);
}

fn scanLocal(self: *Workspace, roots: *const Folders) !void {
    var initial = FileIndex{};
    errdefer initial.deinit(self.allocator);
    try initial.initial(self.allocator, self.io, roots);
    const override = if (self.cacheFor(roots.paths[0])) |dir| try std.fs.path.join(self.allocator, &.{ dir, "index", "files.bin" }) else null;
    defer if (override) |path| self.allocator.free(path);
    const worker = if (initial.more) try FileScan.start(self.allocator, self.io, roots, override) else null;
    if (self.scan) |old| old.destroy();
    self.scan = worker;
    self.installIndex(initial);
}

fn installIndex(self: *Workspace, next: FileIndex) void {
    if (self.files.entries().len != 0) for (next.list.items) |*entry| {
        if (entry.folder) if (self.files.find(entry.path)) |id| {
            entry.expanded = self.files.entries()[id].expanded;
        };
    };
    self.files.deinit(self.allocator);
    self.files = next;
    self.tree_version +%= 1;
}

pub fn indexNext(self: *Workspace) !bool {
    if (self.remote() != null) return false;
    if (self.scan) |scan| {
        const finished = scan.done.load(.acquire);
        if (scan.takeCached()) |cached| {
            self.installIndex(cached);
            return true;
        }
        if (!finished) return false;
        self.scan = null;
        self.files.more = false;
        defer scan.destroy();
        const fresh = try scan.finish() orelse return false;
        self.installIndex(fresh);
        return true;
    }
    return self.files.indexNext(self.allocator, self.io);
}

test "Markdown and Zig drafts share numbering but select their own syntax" {
    const t = std.testing;
    var ws: Workspace = .{ .allocator = t.allocator, .io = t.io };
    defer ws.deinit();
    try ws.startPage();
    try ws.newDraft(.markdown);
    try t.expectEqual(1, ws.tabs.items.len);
    try t.expectEqualStrings("untitled-1.md", ws.doc().name());
    try t.expect(ws.doc().untitled and !ws.doc().dirty());
    try ws.doc().insert("# Draft");
    try ws.doc().index.update(ws.doc());
    try t.expectEqual(.markdown, ws.doc().index.lang);
    try ws.newDraft(.zig);
    try t.expectEqualStrings("untitled-2.zig", ws.doc().name());
    try t.expectEqualStrings("# Draft", ws.tabs.items[0].text());
}

test "switching tabs releases parser scratch without dropping the index" {
    const t = std.testing;
    var ws: Workspace = .{ .allocator = t.allocator, .io = t.io };
    defer ws.deinit();
    try ws.newDraft(.zig);
    try ws.doc().insert("const hello = @import(\"std\");\npub fn main() void {\n}\n");
    try ws.update();
    const index = &ws.doc().index;
    try t.expect(index.scratch.promote(t.allocator).queryCapacity() != 0);
    try ws.newDraft(.zig);
    const previous = &ws.tabs.items[0];
    try t.expectEqual(0, previous.index.scratch.promote(t.allocator).queryCapacity());
    try t.expectEqualStrings("hello", previous.index.symbols.items[0].name(previous));
    try t.expectEqual(1, previous.index.imports.items.len);
    try t.expectEqual(2, previous.index.folds.at(1).?.last);
    try t.expectEqual(previous.revision, previous.index.revision.?);
}

test "memory domains keep documents and parser pages separate across tab changes" {
    const t = std.testing;
    var manager: Memory = undefined;
    var budgets = Memory.Budgets.initFill(4 << 20);
    budgets.set(.background, 8);
    manager.init(t.allocator, budgets);
    {
        var ws: Workspace = .{ .allocator = manager.allocator(.workspace), .io = t.io };
        defer ws.deinit();
        try ws.newDraft(.zig);
        try ws.doc().insert("const first = 123;\n");
        try ws.update();
        const opened = manager.snapshot();
        try t.expect(opened.get(.workspace).live != 0);
        try t.expect(opened.get(.document).live > ws.doc().text().len);
        try t.expect(opened.get(.scratch).live != 0);
        try t.expectError(error.OutOfMemory, ws.doc().encodeAlloc(manager.allocator(.background)));
        try t.expectEqual(opened.get(.document).live, manager.snapshot().get(.document).live);
        try ws.newDraft(.zig);
        try t.expectEqual(0, manager.snapshot().get(.scratch).live);
        try t.expectEqualStrings("const first = 123;\n", ws.tabs.items[0].text());
        try ws.close(0);
        try t.expect(manager.snapshot().get(.document).live < opened.get(.document).live);
    }
    try manager.checkEmpty();
}

test "closing a tab preserves unrelated unsaved documents" {
    const a = std.testing.allocator;
    var ws: Workspace = .{ .allocator = a, .io = std.testing.io };
    defer ws.deinit();
    try ws.newDraft(.zig);
    try ws.newDraft(.zig);
    try ws.doc().insert("hello");
    try ws.close(0);
    try std.testing.expectEqualStrings("hello", ws.doc().text());
    try ws.close(0);
    try std.testing.expect(ws.doc().start_page);
    try std.testing.expectEqual(2, ws.counter);
    const page = ws.doc().uid;
    try ws.doc().insert("ignored");
    try ws.close(0);
    try std.testing.expectEqual(page, ws.doc().uid);
    try std.testing.expect(!ws.doc().dirty());
    try std.testing.expectEqualStrings("", ws.doc().text());
    try ws.newDraft(.zig);
    try std.testing.expectEqual(1, ws.tabs.items.len);
    try std.testing.expect(ws.doc().untitled and !ws.doc().start_page and ws.doc().uid != page);
    try std.testing.expectEqualStrings("untitled-3.zig", ws.doc().name());
    try ws.doc().insert("draft");
    try std.testing.expect(ws.doc().dirty());
    try ws.close(0);
    try ws.adopt(try Doc.init(a, "sample.cpp", "int x;"));
    try std.testing.expectEqual(1, ws.tabs.items.len);
    try std.testing.expectEqualStrings("sample.cpp", ws.doc().name());
    try std.testing.expect(!ws.doc().untitled and !ws.doc().start_page);
}

test "workspace bookmarks survive closing, restarting, editing and removing the last mark" {
    const t = std.testing;
    const a = t.allocator;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "one");
    try tmp.dir.createDirPath(io, "二");
    const first = "one/main.zig";
    const second = "二/main.zig";
    for ([_][]const u8{ first, second }) |file| try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "// first\n// second\n// third\n" });
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const g = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", g);
    const x = try tmp.dir.realPathFileAlloc(io, first, g);
    const y = try tmp.dir.realPathFileAlloc(io, second, g);
    const config = try std.fs.path.join(g, &.{ root, ".zide", "bookmarks.json" });
    {
        var ws = try Workspace.fromPaths(a, io, &.{root});
        defer ws.deinit();
        try ws.open(x);
        try ws.doc().toggleMark(1);
        try ws.open(y);
        try ws.doc().toggleMark(2);
        try t.expectEqualStrings(x, Bookmarks.target(&ws, 0).?.path);
        try t.expectEqualStrings(y, Bookmarks.target(&ws, 1).?.path);
        try ws.close(0);
        try ws.close(0);
        try t.expect(ws.doc().start_page);
        try t.expect(Bookmarks.target(&ws, 0).?.tab == null);
        try Bookmarks.save(&ws, config);
        const saved = try tmp.dir.readFileAlloc(io, ".zide/bookmarks.json", g, .limited(1024));
        try t.expect(std.mem.find(u8, saved, "// second") == null);
    }
    {
        var ws = try Workspace.fromPaths(a, io, &.{root});
        defer ws.deinit();
        try ws.open(y);
        try Bookmarks.load(&ws, config);
        try t.expectEqualSlices(usize, &.{2}, ws.doc().bookmarks.items);
        const closed = Bookmarks.target(&ws, 1).?;
        try t.expect(ws.folders.equal(x, closed.path));
        try ws.open(closed.path);
        try t.expectEqualSlices(usize, &.{1}, ws.doc().bookmarks.items);
        try ws.doc().insert("// new\n");
        Bookmarks.observe(&ws, ws.doc(), 5);
        try t.expect(ws.bookmarks.dirty);
        try t.expectEqualSlices(usize, &.{2}, ws.doc().bookmarks.items);
        try ws.close(0);
        try Bookmarks.remove(&ws, 1);
        try Bookmarks.remove(&ws, 0);
        try t.expect(Bookmarks.target(&ws, 0) == null);
        try Bookmarks.save(&ws, config);
    }
    var ws = try Workspace.fromPaths(a, io, &.{root});
    defer ws.deinit();
    try Bookmarks.load(&ws, config);
    try t.expect(Bookmarks.target(&ws, 0) == null);
    try ws.newDraft(.markdown);
    ws.doc().pinned = true;
    try ws.open(x);
    try t.expectEqual(2, ws.tabs.items.len);
    try t.expect(ws.tabs.items[0].pinned);
}

test "multiple folders keep drafts, index nested roots once and round-trip a portable workspace" {
    const t = std.testing;
    const a = t.allocator;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "client/src");
    try tmp.dir.createDirPath(io, "client/tools");
    try tmp.dir.createDirPath(io, "服务端/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "client/src/main.zig", .data = "pub fn client() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "服务端/src/main.zig", .data = "pub fn server() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "client/tools/lib.zig", .data = "pub const value = 1;\n" });
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const g = arena.allocator();
    const client = try tmp.dir.realPathFileAlloc(io, "client", g);
    const server = try tmp.dir.realPathFileAlloc(io, "服务端", g);
    const tools = try tmp.dir.realPathFileAlloc(io, "client/tools", g);
    const file = try std.fs.path.join(g, &.{ std.fs.path.dirname(client).?, "组合.zide-workspace" });
    var ws = try Workspace.fromPaths(a, io, &.{client});
    defer ws.deinit();
    try t.expectEqual(1, ws.tabs.items.len);
    try t.expect(ws.doc().start_page);
    try ws.open(try tmp.dir.realPathFileAlloc(io, "client/src/main.zig", g));
    try ws.doc().insert("// draft\n");
    try ws.addFolders(&.{ server, tools, server });
    try t.expectEqual(3, ws.folders.paths.len);
    try t.expectError(error.FolderAlreadyAdded, ws.addFolders(&.{client}));
    try t.expectError(error.InvalidWorkspaceFolder, ws.addFolders(&.{ws.doc().path}));
    try t.expect(ws.doc().dirty());
    try t.expectEqualStrings("client\\src\\main.zig", ws.relative(ws.doc().path));
    const mixed = try std.fs.path.join(g, &.{ client, "src/Main.zig" });
    try t.expectEqual(ws.findEntry(ws.doc().path).?, ws.findEntry(mixed).?);
    try t.expectEqual(ws.active, ws.findTab(mixed).?);
    var root_count: usize = 0;
    var lib_count: usize = 0;
    for (ws.entries()) |entry| {
        if (entry.parent == null) root_count += 1;
        if (std.mem.eql(u8, entry.name(), "lib.zig")) {
            lib_count += 1;
            try t.expectEqualStrings(tools, ws.rootFor(entry.path));
        }
    }
    try t.expectEqual(3, root_count);
    try t.expectEqual(1, lib_count);
    try t.expectError(error.InvalidWorkspaceName, ws.folders.save(a, io, ws.doc().path));
    try ws.folders.save(a, io, file);
    try t.expect(!ws.folders.dirty);
    const json = try Dir.cwd().readFileAlloc(io, file, g, .limited(8192));
    try t.expect(std.mem.find(u8, json, ".zig-cache") == null);
    var reopened = try Workspace.fromFile(a, io, file);
    defer reopened.deinit();
    try t.expectEqualStrings("组合", reopened.folders.name);
    try t.expectEqualStrings(ws.folders.key, reopened.folders.key);
    try t.expectEqual(1, reopened.tabs.items.len);
    try t.expect(reopened.doc().start_page);
    try reopened.open(try tmp.dir.realPathFileAlloc(io, "服务端/src/main.zig", g));
    try t.expectEqual(1, reopened.tabs.items.len);
    try t.expectEqualStrings(server, reopened.rootFor(reopened.doc().path));
    try ws.removeFolder(0);
    try t.expect(ws.doc().dirty());
    try t.expect(ws.findEntry(ws.doc().path) == null);
    try t.expectEqualStrings("// draft\npub fn client() void {}\n", ws.doc().text());
    try t.expectEqualStrings(server, ws.folders.paths[0]);
    try ws.removeFolder(1);
    try t.expectError(error.LastWorkspaceFolder, ws.removeFolder(0));
    try t.expectEqual(3, reopened.folders.paths.len);
}
test "invalid workspace manifests fail before indexing" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "bad.zide-workspace", .data = "{\"version\":7,\"folders\":[\".\"]}" });
    const file = try tmp.dir.realPathFileAlloc(t.io, "bad.zide-workspace", t.allocator);
    defer t.allocator.free(file);
    try t.expectError(error.InvalidWorkspace, Workspace.fromFile(t.allocator, t.io, file));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "bad.zide-workspace", .data = "{\"folders\":[]}" });
    try t.expectError(error.EmptyWorkspace, Workspace.fromFile(t.allocator, t.io, file));
}

test "refresh preserves expansion by path, and a missing root leaves the live workspace intact" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "project/src");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "project/src/main.zig", .data = "hello" });
    const root = try tmp.dir.realPathFileAlloc(t.io, "project", t.allocator);
    defer t.allocator.free(root);
    var ws = try fromProject(t.allocator, t.io, root, "src/main.zig");
    defer ws.deinit();
    try ws.doc().insert("draft ");
    ws.files.collapseAll();
    try tmp.dir.createDirPath(t.io, "project/aaa");
    try ws.refresh();
    const upper = try std.ascii.allocUpperString(t.allocator, ws.doc().path);
    defer t.allocator.free(upper);
    const id = ws.findEntry(upper).?;
    try t.expect(!ws.files.visible(id));
    ws.revealFile();
    try t.expect(ws.files.visible(id));
    const before = ws.entries();
    const missing = try std.fs.path.join(t.allocator, &.{ root, "missing" });
    defer t.allocator.free(missing);
    const invalid = Folders{ .paths = &.{ root, missing } };
    try t.expectError(error.FileNotFound, ws.files.rebuild(t.allocator, t.io, &invalid));
    try t.expectEqual(before.ptr, ws.entries().ptr);
    try t.expectEqual(id, ws.findEntry(upper).?);
    try t.expect(ws.files.visible(id));
    try t.expectEqualStrings("draft hello", ws.doc().text());
}

test "an unsupported initial file keeps the workspace usable and reports the original problem" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "archive.zip", .data = "PK\x03\x04\x00" });
    const file = try tmp.dir.realPathFileAlloc(t.io, "archive.zip", t.allocator);
    defer t.allocator.free(file);
    const folders = try Folders.open(t.allocator, t.io, &.{std.fs.path.dirname(file).?});
    var ws = try initFolders(t.allocator, t.io, folders, file);
    defer ws.deinit();
    try t.expect(ws.initial_issue != null);
    try t.expect(ws.doc().start_page);
    const first = ws.doc().uid;
    try t.expectError(error.UnsupportedFileFormat, ws.open(file));
    try t.expectEqual(first, ws.doc().uid);
    try t.expectEqual(1, ws.tabs.items.len);
}
