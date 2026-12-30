//! One read-only job per workspace. Only query a settled caret. A completed
//! window can serve nearby rows immediately, and is never applied to a
//! different buffer, revision or Save As path.
const std = @import("std");
const Doc = @import("document.zig");
const Batch = @import("zide_ui").GitPanel.Blame;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Env = std.process.Environ.Map;
const Blame = @This();
pub const Line = Batch.Line;

const Target = struct {
    uid: u64,
    revision: u64,
    saved: u64,
    row: usize,

    fn from(doc: *const Doc) Target {
        return .{ .uid = doc.uid, .revision = doc.revision, .saved = doc.saved_revision, .row = doc.rowAt(doc.caret.pos) };
    }
};

const Query = struct {
    arena: std.heap.ArenaAllocator,
    io: Io,
    target: Target,
    path: []const u8,
    future: ?Io.Future(void) = null,
    done: Io.Event = .unset,
    result: ?Batch = null,

    fn start(io: Io, env: *const Env, doc: *const Doc, target: Target) !*Query {
        const a = @import("zide_ui").Memory.select(doc.allocator, .background);
        const q = try a.create(Query);
        errdefer a.destroy(q);
        q.* = .{ .arena = .init(a), .io = io, .target = target, .path = try a.dupe(u8, doc.path) };
        errdefer a.free(q.path);
        const bytes = if (doc.dirty()) try doc.encodeAlloc(a) else try a.dupe(u8, doc.originalBytes());
        errdefer a.free(bytes);
        var child_env = try env.clone(a);
        errdefer child_env.deinit();
        q.future = try io.concurrent(run, .{ q, child_env, bytes });
        return q;
    }

    fn run(q: *Query, child_env: Env, bytes: []const u8) void {
        defer q.done.set(q.io);
        var env = child_env;
        defer env.deinit();
        const a = q.arena.child_allocator;
        defer a.free(bytes);
        q.result = Batch.read(q.arena.allocator(), a, q.io, &env, q.path, bytes, q.target.row) catch null;
    }

    fn destroy(q: *Query) void {
        if (q.future) |*future| future.cancel(q.io);
        const a = q.arena.child_allocator;
        q.arena.deinit();
        a.free(q.path);
        a.destroy(q);
    }

    fn matches(q: *const Query, doc: *const Doc) bool {
        return q.target.uid == doc.uid and q.target.revision == doc.revision and q.target.saved == doc.saved_revision and
            std.mem.eql(u8, q.path, doc.path);
    }
};

query: ?*Query = null,
observed: ?Target = null,
changed_at: u64 = 0,
obsolete: bool = false,

pub fn deinit(self: *Blame) void {
    if (self.query) |q| q.destroy();
    self.* = .{};
}

/// An external Git command or branch switch can change attribution while
/// leaving the document revision unchanged.
pub fn invalidate(self: *Blame) void {
    self.obsolete = true;
    self.observed = null;
}

pub fn get(self: *const Blame, doc: *const Doc, row: usize) ?Line {
    const q = self.query orelse return null;
    if (self.obsolete or q.future != null or !q.matches(doc)) return null;
    const batch = if (q.result) |*result| result else return null;
    return batch.get(row);
}

pub fn poll(self: *Blame, io: Io, env: *const Env, visible: ?*const Doc, now_ms: u64) !bool {
    var changed = false;
    if (self.query) |q| if (q.future) |*future| {
        if (q.done.isSet()) {
            future.await(io);
            q.future = null;
            changed = true;
        }
    };
    if (visible == null or visible.?.untitled) {
        self.invalidate();
        if (self.query) |q| if (q.future == null) self.deinit();
        return changed;
    }
    const doc = visible.?;
    const target = Target.from(doc);
    if (self.observed == null or !std.meta.eql(self.observed.?, target)) {
        self.observed = target;
        self.changed_at = now_ms;
    }
    if (self.query) |q| {
        if (q.future != null) return changed;
        // Negative cache for untracked files and non-repositories. Retry on
        // refresh, focus change, edit, save, or switching documents.
        if (!self.obsolete and q.matches(doc) and (q.result == null or q.result.?.get(target.row) != null)) return changed;
        q.destroy();
        self.query = null;
    }
    if (now_ms -| self.changed_at < 160) return changed;
    // An empty file or the virtual row after a final newline is not a Git line.
    if (doc.startOf(target.row) == doc.text().len) return changed;
    self.obsolete = false;
    self.query = Query.start(io, env, doc, target) catch |err| {
        self.changed_at = now_ms +| 5000;
        return err;
    };
    return changed;
}
