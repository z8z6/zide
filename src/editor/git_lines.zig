//! Compare an open buffer with HEAD, independently of the index and blame.
//! Git runs only on first use or invalidation. Edits reuse the cached blob.
const std = @import("std");
const Local = @import("zide_ui").GitPanel.Local;
const Doc = @import("document.zig");
const A = std.mem.Allocator;
const Env = std.process.Environ.Map;
const Io = std.Io;
const Str = []const u8;
const Lines = @This();

pub const Mark = packed struct(u8) {
    kind: enum(u2) { none, added, modified } = .none,
    above: bool = false,
    below: bool = false,
    _: u4 = 0,
};

fn split(a: A, text: Str) ![]Str {
    var list: std.ArrayList(Str) = .empty;
    var rest = text;
    while (rest.len != 0) {
        if (list.items.len >= 250000) return error.TooManyLines;
        const end = if (std.mem.findScalar(u8, rest, '\n')) |i| i + 1 else rest.len;
        try list.append(a, rest[0..end]);
        rest = rest[end..];
    }
    return list.items;
}

fn equal(left: Str, right: Str) bool {
    if (std.mem.eql(u8, left, right)) return true;
    const long = if (left.len > right.len) left else right;
    const short = if (left.len > right.len) right else left;
    return long.len == short.len + 1 and std.mem.endsWith(u8, long, "\r\n") and short[short.len - 1] == '\n' and std.mem.eql(u8, long[0 .. long.len - 2], short[0 .. short.len - 1]);
}

fn hunk(marks: []Mark, start: usize, removed: usize, added: usize) void {
    const paired = @min(removed, added);
    for (marks[start..][0..paired]) |*m| m.kind = .modified;
    for (marks[start + paired ..][0 .. added - paired]) |*m| m.kind = .added;
    if (removed > added) {
        if (start + added == 0) marks[0].above = true else marks[start + added - 1].below = true;
    }
}

// Myers shortest edit path. Each diagonal stores the furthest old line
// reached and its predecessor. Bound the trace for wholesale rewrites.
const Step = struct { x: u32, insert: bool };
fn compare(a: A, base: Str, text: Str) ![]Mark {
    if (std.mem.eql(u8, base, text)) return &.{};
    const before = try split(a, base);
    const after = try split(a, text);
    var first: usize = 0;
    while (first < before.len and first < after.len and equal(before[first], after[first])) first += 1;
    var n = before.len;
    var m = after.len;
    while (n > first and m > first and equal(before[n - 1], after[m - 1])) {
        n -= 1;
        m -= 1;
    }
    if (first == n and first == m) return &.{};
    const marks = try a.alloc(Mark, @max(1, after.len));
    @memset(marks, .{});
    n -= first;
    m -= first;
    if (n != 0 and m != 0 and @max(n, m) - @min(n, m) <= 1024) {
        var trace: [1025][]Step = undefined;
        for (0..@min(n + m, 1024) + 1) |d| {
            trace[d] = try a.alloc(Step, d + 1);
            for (0..d + 1) |k| {
                const insert = d > 0 and (k == 0 or (k < d and trace[d - 1][k - 1].x < trace[d - 1][k].x));
                var x: usize = if (d == 0) 0 else if (insert) trace[d - 1][k].x else trace[d - 1][k - 1].x + 1;
                var y = x + d - 2 * k;
                while (x < n and y < m and equal(before[first + x], after[first + y])) {
                    x += 1;
                    y += 1;
                }
                trace[d][k] = .{ .x = @intCast(x), .insert = insert };
                if (x != n or y != m) continue;
                var depth = d;
                var diag = k;
                var old_end = x;
                var new_end = y;
                while (depth > 0) {
                    const s = trace[depth][diag];
                    const edge = if (s.insert) trace[depth - 1][diag].x else trace[depth - 1][diag - 1].x + 1;
                    if (edge < x) {
                        hunk(marks, first + y, old_end - x, new_end - y);
                        y -= x - edge;
                        x = edge;
                        old_end = x;
                        new_end = y;
                    }
                    if (s.insert) y -= 1 else {
                        x -= 1;
                        diag -= 1;
                    }
                    depth -= 1;
                }
                hunk(marks, first + y, old_end - x, new_end - y);
                return marks;
            }
        }
    }
    hunk(marks, first, n, m);
    return marks;
}

const Job = struct {
    arena: std.heap.ArenaAllocator,
    io: Io,
    path: Str,
    revision: u64,
    snapshot: Str,
    base: ?Str,
    marks: []const Mark = &.{},
    future: ?Io.Future(void) = null,
    done: Io.Event = .unset,

    fn read(self: *Job, env: *Env) !?Str {
        const a = self.arena.allocator();
        const exe = try Local.executable(a, self.io, env);
        try Local.configure(env);
        const dir = std.fs.path.dirname(self.path) orelse return null;
        const name = std.fs.path.basename(self.path);
        const object = try std.fmt.allocPrint(a, "HEAD:./{s}", .{name});
        const prefix = [_]Str{ exe, "--no-pager", "--literal-pathspecs", "-c", "core.fsmonitor=false" };
        for ([_][]const Str{ &(prefix ++ [_]Str{ "cat-file", "blob", object }), &(prefix ++ [_]Str{ "ls-files", "--cached", "--others", "--exclude-standard", "-z", "--", name }) }, 0..) |argv, i| {
            const result = try std.process.run(a, self.io, .{
                .argv = argv,
                .cwd = .{ .path = dir },
                .environ_map = env,
                .create_no_window = true,
                .stdout_limit = .limited(Doc.max_bytes),
                .stderr_limit = .limited(8192),
                .timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
            });
            if (result.term != .exited or result.term.exited != 0) continue;
            if (i == 1) return if (result.stdout.len == 0) null else "";
            if (std.mem.findScalar(u8, result.stdout, 0) != null) return null;
            return if (std.mem.startsWith(u8, result.stdout, "\xef\xbb\xbf")) result.stdout[3..] else result.stdout;
        }
        return null;
    }

    fn run(self: *Job, child: ?Env) void {
        defer self.done.set(self.io);
        if (child) |copy| {
            var env = copy;
            defer env.deinit();
            self.base = self.read(&env) catch null;
        }
        const base = self.base orelse return;
        self.marks = compare(self.arena.allocator(), base, self.snapshot) catch &.{};
    }
    fn destroy(self: *Job) void {
        if (self.future) |*future| future.cancel(self.io);
        const a = self.arena.child_allocator;
        self.arena.deinit();
        a.destroy(self);
    }
};

job: ?*Job = null,
path: ?Str = null,
base: ?Str = null,
marks: []const Mark = &.{},
revision: ?u64 = null,
observed: ?u64 = null,
due: u64 = 0,
obsolete: bool = false,

pub fn invalidate(self: *Lines) void {
    self.obsolete = true;
}

pub fn deinit(self: *Lines, a: A) void {
    if (self.job) |job| job.destroy();
    if (self.path) |p| a.free(p);
    if (self.base) |b| a.free(b);
    a.free(self.marks);
    self.* = .{};
}

pub fn poll(self: *Lines, io: Io, env: *const Env, doc: *const Doc, now: u64) !bool {
    if (!doc.isText() or doc.untitled or doc.path.len == 0) return false;
    const a = doc.allocator;
    var changed = false;
    if (self.job) |job| {
        if (!job.done.isSet()) return false;
        job.future.?.await(io);
        job.future = null;
        self.job = null;
        defer job.destroy();
        if (!self.obsolete and std.mem.eql(u8, job.path, doc.path)) {
            if (self.path == null) {
                const blob = if (job.base) |b| try a.dupe(u8, b) else null;
                errdefer if (blob) |b| a.free(b);
                self.path = try a.dupe(u8, job.path);
                self.base = blob;
            }
            if (job.revision == doc.revision) {
                const marks = try a.dupe(Mark, job.marks);
                a.free(self.marks);
                self.marks = marks;
                self.revision = job.revision;
                changed = true;
            }
        }
    }
    if (self.obsolete or (self.path != null and !std.mem.eql(u8, self.path.?, doc.path))) {
        self.deinit(a);
        changed = true;
    }
    if (self.revision == doc.revision or (self.path != null and self.base == null)) return changed;
    if (self.observed != doc.revision) {
        self.observed = doc.revision;
        self.due = now + 100;
    }
    if (now < self.due) return changed;
    self.due = now + 3000;
    const jobs = @import("zide_ui").Memory.select(a, .background);
    const job = try jobs.create(Job);
    job.* = .{ .io = io, .arena = .init(jobs), .revision = doc.revision, .snapshot = "", .base = self.base, .path = "" };
    errdefer job.destroy();
    job.path = try job.arena.allocator().dupe(u8, doc.path);
    job.snapshot = try job.arena.allocator().dupe(u8, doc.text());
    var child = if (self.path == null) try env.clone(jobs) else null;
    errdefer if (child) |*e| e.deinit();
    job.future = try io.concurrent(Job.run, .{ job, child });
    self.job = job;
    return changed;
}

test "git lines separate changes, additions and deletions and ignore CRLF" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = std.testing;
    const marks = try compare(a, "top\nA\nB\nC\nD\nE\nF\n", "A\r\nnew\r\nC\r\nD\r\nextra\r\nE\r\n");
    try t.expect(marks[0].above);
    try t.expectEqual(.modified, marks[1].kind);
    try t.expectEqual(.none, marks[2].kind);
    try t.expectEqual(.added, marks[4].kind);
    try t.expect(marks[5].below);
    try t.expectEqual(0, (try compare(a, "a\r\n", "a\n")).len);
    try t.expect((try compare(a, "a\n", ""))[0].above);
    try t.expectEqual(.added, (try compare(a, "", "x"))[0].kind);
}

test "git lines read HEAD and follow in-memory edits and undo" {
    const t = std.testing;
    var env = try t.environ.createMap(t.allocator);
    defer env.deinit();
    const file = env.get("ZIDE_GIT_LINES_FIXTURE") orelse return error.SkipZigTest;
    var doc = try Doc.init(t.allocator, file, "");
    defer doc.deinit();
    const lines = &doc.git_lines;
    _ = try lines.poll(t.io, &env, &doc, 0);
    _ = try lines.poll(t.io, &env, &doc, 200);
    try lines.job.?.done.wait(t.io);
    _ = try lines.poll(t.io, &env, &doc, 300);
    try t.expect(lines.base != null and lines.base.?.len != 0);
    try doc.insert(lines.base.?);
    for (0..3) |i| {
        if (i == 1) try doc.replace(.{ .start = 0, .end = 0 }, "// new\n", null);
        if (i == 2) try doc.undo(false);
        const now = 500 + i * 500;
        _ = try lines.poll(t.io, &env, &doc, now);
        _ = try lines.poll(t.io, &env, &doc, now + 200);
        try lines.job.?.done.wait(t.io);
        _ = try lines.poll(t.io, &env, &doc, now + 300);
        if (i == 1) try t.expectEqual(.added, lines.marks[0].kind) else try t.expectEqual(0, lines.marks.len);
    }
}
