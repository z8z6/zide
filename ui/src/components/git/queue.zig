//! Edits are mutable only while reviewing a plan. The worker borrows the
//! frozen queue just like the graph itself until the panel joins the job.
const std = @import("std");
const Plan = @import("plan.zig");
const Graph = @import("graph.zig");
const Status = @import("model.zig").Status;
const Allocator = std.mem.Allocator;
const Queue = @This();
const Edit = Plan.Edit;
const Error = Plan.Error;

pub const capacity = 32; // Independent operations. A merge has a growable input list.
items: [capacity]Edit = undefined,
count: usize = 0,
selected: usize = 0,
version: u64 = 1,
memory: ?Allocator = null,

pub fn current(self: *const Queue) ?Edit {
    if (self.selected >= self.count) return null;
    return self.items[self.selected];
}

pub fn branchIndex(self: *const Queue, name: []const u8) ?usize {
    for (self.items[0..self.count], 0..) |step, i| {
        if (step.kind == .branch and std.mem.eql(u8, step.name, name)) return i;
    }
    return null;
}

fn drop(self: *Queue, edit: *Edit) void {
    const a = self.memory orelse return;
    if (edit.kind == .branch) a.free(edit.name);
    edit.extra.deinit(a);
}

pub fn clear(self: *Queue) void {
    for (self.items[0..self.count]) |*edit| self.drop(edit);
    self.* = .{ .version = self.version +% 1 };
}

pub fn remove(self: *Queue) Error!void {
    if (self.count == 0) return;
    const i = self.selected;
    if (self.items[i].kind == .branch) {
        for (self.items[i + 1 .. self.count]) |other| {
            if (std.mem.eql(u8, other.name, self.items[i].name)) return error.BranchInUse;
        }
    }
    self.drop(&self.items[i]);
    std.mem.copyForwards(Edit, self.items[i .. self.count - 1], self.items[i + 1 .. self.count]);
    self.count -= 1;
    self.selected = @min(i, self.count -| 1);
    self.version +%= 1;
}

pub fn move(self: *Queue, g: *const Graph, repo: *const Status, up: bool) Error!void {
    if (self.count < 2) return;
    const i = self.selected;
    const j = if (up) i -| 1 else @min(self.count - 1, i + 1);
    if (i == j) return;
    std.mem.swap(Edit, &self.items[i], &self.items[j]);
    errdefer std.mem.swap(Edit, &self.items[i], &self.items[j]);
    var storage: [capacity]Plan = undefined;
    _ = try self.inspect(g, repo, &storage);
    self.selected = j;
    self.version +%= 1;
}

fn allocator(self: *Queue, a: Allocator) Allocator {
    if (self.memory == null) self.memory = a;
    return self.memory.?;
}

fn namesConflict(left: []const u8, right: []const u8) bool {
    const n = @min(left.len, right.len);
    if (!std.ascii.eqlIgnoreCase(left[0..n], right[0..n])) return false;
    if (left.len == right.len) return true;
    return (if (left.len > right.len) left else right)[n] == '/';
}

pub fn newBranch(self: *Queue, a: Allocator, g: *const Graph, repo: *const Status, base: usize, name: []const u8) Error!void {
    if (!Plan.validName(name)) return error.InvalidBranch;
    for (g.nodes) |node| for (node.refs) |ref| {
        if ((ref.kind == .current or ref.kind == .local) and namesConflict(ref.name, name)) return error.ExistingBranch;
    };
    for (self.items[0..self.count]) |other| {
        if (other.kind == .branch and namesConflict(other.name, name)) return error.ExistingBranch;
    }
    const owned = try self.allocator(a).dupe(u8, name);
    errdefer self.memory.?.free(owned);
    try self.insert(g, repo, .{ .kind = .branch, .from = base, .name = owned });
}

fn insert(self: *Queue, g: *const Graph, repo: *const Status, edit: Edit) Error!void {
    if (self.count >= capacity) return error.PlanFull;
    self.items[self.count] = edit;
    self.items[self.count].id = self.version;
    self.count += 1;
    errdefer self.count -= 1;
    var storage: [capacity]Plan = undefined;
    _ = try self.inspect(g, repo, &storage);
    self.selected = self.count - 1;
    self.version +%= 1;
}

/// Dragging several commits directly to one branch feeds the same merge.
pub fn add(self: *Queue, a: Allocator, g: *const Graph, repo: *const Status, edit: Edit) Error!void {
    if (edit.kind == .branch or edit.extra.items.len != 0) return error.InvalidGitLog;
    if (edit.to != Plan.none) {
        if (edit.from == edit.to) return error.SameCommit;
        for (self.items[0..self.count], 0..) |other, i| {
            if (edit.kind != other.kind or edit.to != other.to or !std.mem.eql(u8, edit.name, other.name)) continue;
            if (edit.kind == .merge) return self.addInput(a, g, repo, i, edit.from);
            if (edit.from == other.from) return error.DuplicateStep;
        }
    }
    try self.insert(g, repo, edit);
}

pub fn addInput(self: *Queue, a: Allocator, g: *const Graph, repo: *const Status, index: usize, source: usize) Error!void {
    if (index >= self.count or self.items[index].kind == .branch or source >= g.nodes.len) return error.InvalidGitLog;
    const edit = &self.items[index];
    for (0..edit.inputCount()) |i| if (edit.input(i) == source) return error.DuplicateInput;
    if (edit.kind != .merge) {
        const before = edit.from;
        errdefer edit.from = before;
        edit.from = source;
        var storage: [capacity]Plan = undefined;
        _ = try self.inspect(g, repo, &storage);
    } else if (edit.from == Plan.none) edit.from = source else try edit.extra.append(self.allocator(a), source);
    self.selected = index;
    self.version +%= 1;
}

pub fn disconnect(self: *Queue, index: usize, slot: usize) void {
    if (index >= self.count or self.items[index].kind == .branch) return;
    const edit = &self.items[index];
    if (slot >= edit.inputCount()) return;
    if (slot == 0) {
        edit.from = if (edit.extra.items.len == 0) Plan.none else edit.extra.orderedRemove(0);
    } else _ = edit.extra.orderedRemove(slot - 1);
    self.selected = index;
    self.version +%= 1;
}

/// Output is a single replaceable connection. A synthetic branch must be
/// created by a preceding step. Rejected drops preserve the old connection.
pub fn connect(self: *Queue, g: *const Graph, repo: *const Status, index: usize, target: usize, branch: ?usize) Error!void {
    if (index >= self.count or self.items[index].kind == .branch or target >= g.nodes.len) return error.InvalidGitLog;
    if (self.items[index].kind == .rebase and branch != null) return error.MissingLocalBranch;
    const before = self.*;
    errdefer self.* = before;
    var merge_index = index;
    const name = if (branch) |j| blk: {
        if (j >= self.count or self.items[j].kind != .branch) return error.MissingBranchStep;
        const create = self.items[j];
        // Creating a merge node first is just as valid as creating the
        // output first. Place its prerequisite immediately before it.
        if (j > index) {
            std.mem.copyBackwards(Edit, self.items[index + 1 .. j + 1], self.items[index..j]);
            self.items[index] = create;
            merge_index += 1;
        }
        break :blk create.name;
    } else "";
    const edit = &self.items[merge_index];
    edit.to = target;
    edit.name = name;
    var storage: [capacity]Plan = undefined;
    _ = try self.inspect(g, repo, &storage);
    self.selected = merge_index;
    self.version +%= 1;
}

/// Recompute branch switches after every edit. Draft merge nodes may still
/// have open sockets here. compile() refuses to execute an incomplete plan.
pub fn inspect(self: *const Queue, g: *const Graph, repo: *const Status, out: *[capacity]Plan) Error![]const Plan {
    if (self.count > capacity) return error.InvalidGitLog;
    var checked_out: ?[]const u8 = if (repo.detached) null else repo.branch;
    for (self.items[0..self.count], 0..) |edit, i| {
        var action = try Plan.resolve(g, repo, edit);
        if (action.pending_branch) {
            const j = self.branchIndex(edit.name) orelse return error.MissingBranchStep;
            if (j >= i or self.items[j].from != edit.to) return error.MissingBranchStep;
        }
        if (action.kind != .branch and action.ready) {
            action.switch_branch = checked_out == null or !std.mem.eql(u8, checked_out.?, action.branch.name);
            checked_out = action.branch.name;
            if (action.kind == .rebase) {
                for (out[0..i]) |prior| {
                    if (std.mem.eql(u8, prior.branch.name, action.branch.name)) return error.RebaseAfterEdit;
                }
            }
        }
        out[i] = action;
    }
    return out[0..self.count];
}

pub fn compile(self: *const Queue, g: *const Graph, repo: *const Status, out: *[capacity]Plan) Error![]const Plan {
    if (self.count == 0) return error.InvalidGitLog;
    const actions = try self.inspect(g, repo, out);
    for (actions) |plan| if (!plan.ready) return error.IncompleteMerge;
    return actions;
}

fn mapNode(previous: *const Graph, next: *const Graph, index: usize) Error!usize {
    if (index == Plan.none) return Plan.none;
    if (index >= previous.nodes.len) return error.InvalidGitLog;
    const old = &previous.nodes[index];
    const new_index = next.find(old.commit.oid) orelse return error.InvalidGitLog;
    if (Plan.local(old) catch null) |ref| {
        const now = try Plan.local(&next.nodes[new_index]) orelse return error.InvalidGitLog;
        if (!std.mem.eql(u8, ref.name, now.name)) return error.InvalidGitLog;
    }
    return new_index;
}

/// The caller discards the entire plan if any referenced tip disappears.
pub fn rebind(self: *Queue, previous: *const Graph, next: *const Graph, repo: *const Status) Error!void {
    if (self.count == 0) return;
    for (self.items[0..self.count]) |*edit| {
        edit.from = try mapNode(previous, next, edit.from);
        edit.to = try mapNode(previous, next, edit.to);
        for (edit.extra.items) |*index| index.* = try mapNode(previous, next, index.*);
    }
    var storage: [capacity]Plan = undefined;
    _ = try self.inspect(next, repo, &storage);
    self.version +%= 1;
}

test "merge inputs grow independently of plan length and only one output is bound" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const nodes = try a.alloc(Graph.Node, 82);
    for (nodes, 0..) |*node, i| {
        const id = try std.fmt.allocPrint(a, "{x:0>40}", .{i + 1});
        const refs = try a.alloc(Graph.Ref, 1);
        refs[0] = .{ .name = try std.fmt.allocPrint(a, "topic/{d}", .{i}), .row = i, .kind = if (i == 0) .current else .local };
        node.* = .{ .commit = .{ .oid = id, .date = "", .subject = refs[0].name, .author = "Test" }, .parents = "", .refs = refs };
    }
    const g: Graph = .{ .nodes = nodes, .head = 0 };
    const repo: Status = .{ .root = "", .branch = "topic/0", .head = nodes[0].commit.oid };
    var q = Queue{};
    defer q.clear();
    var storage: [capacity]Plan = undefined;
    try q.add(t.allocator, &g, &repo, .{ .kind = .merge });
    try t.expectError(error.IncompleteMerge, q.compile(&g, &repo, &storage));
    for (1..81) |i| try q.addInput(t.allocator, &g, &repo, 0, i);
    try t.expectError(error.DuplicateInput, q.addInput(t.allocator, &g, &repo, 0, 1));
    try t.expectError(error.IncompleteMerge, q.compile(&g, &repo, &storage));
    try q.connect(&g, &repo, 0, 81, null);
    try t.expect((try q.compile(&g, &repo, &storage))[0].switch_branch);
    try q.connect(&g, &repo, 0, 0, null);
    const initial = (try q.compile(&g, &repo, &storage))[0];
    try t.expect(!initial.switch_branch and initial.sourceCount() == 80);
    const args = (try initial.arguments(a, .apply)).?;
    try t.expectEqual(84, args.len);
    try t.expectEqualStrings("merge", args[0]);
    try t.expectEqualStrings(nodes[80].commit.oid, args[83]);
    q.disconnect(0, 0);
    q.disconnect(0, 17);
    try t.expectEqual(78, q.items[0].inputCount());
    try t.expectEqual(2, q.items[0].input(0));
    const old_version = q.version;
    try q.newBranch(t.allocator, &g, &repo, 0, "发布/mix");
    try t.expectError(error.ExistingBranch, q.newBranch(t.allocator, &g, &repo, 0, "发布/mix/tag"));
    try t.expectError(error.ExistingBranch, q.newBranch(t.allocator, &g, &repo, 0, "topic"));
    try q.connect(&g, &repo, 0, 0, 1);
    try t.expect(q.version != old_version and q.selected == 1);
    const actions = try q.compile(&g, &repo, &storage);
    try t.expectEqual(2, actions.len);
    try t.expect(actions[0].kind == .branch and !actions[0].switch_branch);
    try t.expectEqualStrings("发布/mix", actions[1].branch.name);
    try t.expect(actions[1].switch_branch and actions[1].sourceCount() == 78);
    try t.expectError(error.MissingBranchStep, q.move(&g, &repo, true));
    q.selected = 0;
    try t.expectError(error.BranchInUse, q.remove());
    try q.connect(&g, &repo, 1, 0, null);
    q.selected = 0;
    try q.remove();
    try q.add(t.allocator, &g, &repo, .{ .kind = .merge, .from = 81, .to = 0 });
    try t.expectEqual(1, q.count);
    try t.expectEqual(79, q.items[0].inputCount());
    try q.add(t.allocator, &g, &repo, .{ .kind = .pick, .from = 10, .to = 81 });
    try q.move(&g, &repo, true);
    const reordered = try q.compile(&g, &repo, &storage);
    try t.expect(reordered[0].kind == .pick and reordered[0].switch_branch and reordered[1].switch_branch);
}

test "planned local branch names reject invalid ref components without shell parsing" {
    const t = std.testing;
    for ([_][]const u8{ "", "-d", "HEAD", "a b", "ref..log", "foo/.hidden", "/base", "x/", "abc.lock/one", "foo^", "name.", "x\\y", "a@{1}", "a\tb", "aa//cc" }) |name|
        try t.expect(!Plan.validName(name));
    for ([_][]const u8{ "release/nightly", "测试/发布", "bug-'speaker", "a&b", "mix.v1" }) |name|
        try t.expect(Plan.validName(name));
}
