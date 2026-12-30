//! One immutable preview. Open buffers retain undo history, closed files
//! keep their raw line endings and BOM. Validate everything before writing.
const std = @import("std");
const Doc = @import("document.zig");
const Workspace = @import("workspace.zig");
const wire = @import("../lsp/protocol.zig");
const Edit = @import("../lsp/rename.zig").Edit;
const paths = @import("../workspace/path.zig");
const writeFile = @import("autosave.zig").writeFile;
const A = std.mem.Allocator;
const Str = []const u8;
const Plan = @This();
const File = struct {
    path: Str,
    before: Str,
    after: Str,
    uid: ?u64,
    revision: ?u64,
};
const Row = struct { file: usize, line: usize, col: usize, context: Str, start: usize, end: usize };
arena: std.heap.ArenaAllocator,
files: []const File,
rows: []const Row,
old: Str,
new: Str,

pub fn deinit(self: *Plan) void {
    self.arena.deinit();
}

fn checkPath(ws: *Workspace, path: Str) !void {
    if (ws.remote() != null or ws.folders.owner(path) == null) return error.OutsideWorkspace;
    const real = try std.Io.Dir.cwd().realPathFileAlloc(ws.io, path, ws.allocator);
    defer ws.allocator.free(real);
    if (!paths.equal(real, path)) return error.UnsafeRenamePath;
}

fn partOfName(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '$' or ch >= 128;
}

fn read(ws: *Workspace, a: A, path: Str) !Str {
    return std.Io.Dir.cwd().readFileAlloc(ws.io, path, a, .limited(Doc.max_bytes));
}

pub fn init(ws: *Workspace, edits: []const Edit, old: Str, new: Str) !Plan {
    var arena = std.heap.ArenaAllocator.init(ws.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    var files: std.ArrayList(File) = .empty;
    const rows = try a.alloc(Row, edits.len);
    var found = false;
    var total: usize = 0;
    var i: usize = 0;
    while (i < edits.len) {
        const path = try a.dupe(u8, edits[i].path);
        try checkPath(ws, path);
        const doc = if (ws.findTab(path)) |index| &ws.tabs.items[index] else null;
        const before = if (doc) |d| blk: {
            if (!d.isText() or (edits[i].revision != null and edits[i].revision != d.revision)) return error.FileChanged;
            break :blk try a.dupe(u8, d.text());
        } else blk: {
            if (edits[i].revision != null) return error.FileChanged;
            break :blk try read(ws, a, path);
        };
        total += before.len;
        if (total > 128 * 1024 * 1024) return error.RenameTooLarge;
        if (!std.unicode.utf8ValidateSlice(before) or std.mem.findScalar(u8, before, 0) != null) return error.InvalidEncoding;
        const bom: usize = if (doc == null and std.mem.startsWith(u8, before, "\xef\xbb\xbf")) 3 else 0;
        var cursor: wire.PositionCursor = .{};
        var out: std.ArrayList(u8) = .empty;
        try out.ensureTotalCapacity(a, before.len);
        var prev: usize = 0;
        while (i < edits.len and paths.equal(edits[i].path, path)) : (i += 1) {
            const e = edits[i];
            const start = bom + try cursor.advance(before[bom..], e.start);
            const end = bom + try cursor.advance(before[bom..], e.end);
            if (!std.mem.eql(u8, before[start..end], old)) return error.FileChanged;
            if ((start > bom and partOfName(before[start - 1])) or (end < before.len and partOfName(before[end]))) return error.FileChanged;
            if (doc == ws.doc() and start <= ws.doc().caret.pos and ws.doc().caret.pos <= end) found = true;
            const left = std.mem.findScalarLast(u8, before[start -| 96..start], '\n');
            var from = if (left) |pos| (start -| 96) + pos + 1 else @max(bom, start -| 96);
            while (from < start and (before[from] & 0xc0 == 0x80 or before[from] == ' ' or before[from] == '\t')) from += 1;
            var to = @min(before.len, end + 128);
            if (std.mem.findAny(u8, before[end..to], "\r\n")) |n| to = end + n;
            while (to < before.len and before[to] & 0xc0 == 0x80) to -= 1;
            rows[i] = .{ .file = files.items.len, .line = e.start.line + 1, .col = e.start.character + 1, .context = before[from..to], .start = start - from, .end = end - from };
            if (out.items.len + start - prev + new.len > Doc.max_bytes) return error.RenameTooLarge;
            try out.appendSlice(a, before[prev..start]);
            try out.appendSlice(a, new);
            prev = end;
        }
        try out.appendSlice(a, before[prev..]);
        if (out.items.len > Doc.max_bytes) return error.RenameTooLarge;
        try files.append(a, .{ .path = path, .before = before, .after = out.items, .uid = if (doc) |d| d.uid else null, .revision = if (doc) |d| d.revision else null });
    }
    if (!found) return error.IncompleteRename;
    const old_copy = try a.dupe(u8, old);
    const new_copy = try a.dupe(u8, new);
    return .{ .arena = arena, .files = files.items, .rows = rows, .old = old_copy, .new = new_copy };
}

fn update(ws: *Workspace, file: File, reverse: bool) !void {
    if (file.uid) |uid| {
        const doc = &ws.tabs.items[ws.findUid(uid) orelse return error.FileChanged];
        if (reverse) return doc.undo(false);
        if (!try @import("../format/text.zig").apply(doc, file.after)) return error.InvalidRename;
    } else {
        try writeFile(ws.io, ws.allocator, file.path, if (reverse) file.after else file.before, if (reverse) file.before else file.after);
    }
}

pub fn apply(self: *const Plan, ws: *Workspace) !void {
    // A user can visit an unopened caller while reviewing the docked panel.
    // Keep those changes in the newly opened editor's undo history.
    var arena = std.heap.ArenaAllocator.init(ws.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const staged = try a.dupe(File, self.files);
    for (staged) |*file| {
        try checkPath(ws, file.path);
        const disk = try read(ws, ws.allocator, file.path);
        defer ws.allocator.free(disk);
        if (ws.findTab(file.path)) |index| {
            const d = &ws.tabs.items[index];
            if (file.uid == null) {
                if (!d.isText() or d.dirty() or !std.mem.eql(u8, disk, file.before) or !std.mem.eql(u8, d.originalBytes(), disk)) return error.FileChanged;
                const after = try Doc.init(a, file.path, file.after);
                file.* = .{ .path = file.path, .before = d.text(), .after = after.text(), .revision = d.revision, .uid = d.uid };
            }
            if (d.uid != file.uid or d.revision != file.revision or !std.mem.eql(u8, d.text(), file.before) or !std.mem.eql(u8, d.originalBytes(), disk) or d.autosave.job != null) return error.FileChanged;
        } else if (file.uid != null or !std.mem.eql(u8, disk, file.before)) return error.FileChanged;
    }
    for (staged, 0..) |file, i| {
        update(ws, file, false) catch |err| {
            var n = i;
            var failed = false;
            while (n > 0) {
                n -= 1;
                update(ws, staged[n], true) catch {
                    failed = true;
                };
            }
            if (failed) return error.RenameRollbackFailed;
            return err;
        };
    }
}

test "rename previews and checks an unopened caller, preserves BOM and CRLF and open undo" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const raw = "\xef\xbb\xbf// hello\r\nfoo(); foo();\r\n";
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a.cpp", .data = "int foo();" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "b.cpp", .data = raw });
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const x = try tmp.dir.realPathFileAlloc(t.io, "a.cpp", a);
    const y = try tmp.dir.realPathFileAlloc(t.io, "b.cpp", a);
    var ws = try Workspace.fromPaths(t.allocator, t.io, &.{root});
    defer ws.deinit();
    try ws.open(x);
    ws.doc().move(5, false);
    var plan = try init(&ws, &.{
        .{ .path = x, .start = .{ .line = 0, .character = 4 }, .end = .{ .line = 0, .character = 7 } },
        .{ .path = y, .start = .{ .line = 1, .character = 0 }, .end = .{ .line = 1, .character = 3 } },
        .{ .path = y, .start = .{ .line = 1, .character = 7 }, .end = .{ .line = 1, .character = 10 } },
    }, "foo", "renamed");
    defer plan.deinit();
    try t.expectEqual(3, plan.rows.len);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "b.cpp", .data = "external change" });
    try t.expectError(error.FileChanged, plan.apply(&ws));
    try t.expectEqualStrings("int foo();", ws.doc().text());
    try tmp.dir.writeFile(t.io, .{ .sub_path = "b.cpp", .data = raw });
    try plan.apply(&ws);
    try t.expectEqualStrings("int renamed();", ws.doc().text());
    try t.expectEqualStrings("\xef\xbb\xbf// hello\r\nrenamed(); renamed();\r\n", try read(&ws, a, y));
    try ws.doc().undo(false);
    try t.expectEqualStrings("int foo();", ws.doc().text());
    try tmp.dir.writeFile(t.io, .{ .sub_path = "b.cpp", .data = raw });
    try ws.open(y);
    try plan.apply(&ws);
    try t.expectEqualStrings("// hello\nrenamed(); renamed();\n", ws.doc().text());
    try t.expectEqualStrings(raw, try read(&ws, a, y));
}
