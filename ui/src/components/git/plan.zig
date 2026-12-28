//! An action describes the exact arguments presented and executed. Source
//! commits stay pinned to the graph snapshot even across a branch switch.
const std = @import("std");
const Graph = @import("graph.zig");
const model = @import("model.zig");
const Plan = @This();
const Allocator = std.mem.Allocator;
pub const Queue = @import("queue.zig");
pub const Kind = enum { merge, pick, rebase, branch };
pub const none = std.math.maxInt(usize);
pub const Edit = struct {
    kind: Kind,
    from: usize = none,
    to: usize = none,
    /// For branch creation the queue owns the name. A merge can borrow
    /// that name to address the new branch rather than the original ref.
    name: []const u8 = "",
    extra: std.ArrayList(usize) = .empty,
    id: u64 = 0,

    pub fn inputCount(self: *const Edit) usize {
        return if (self.from == none) 0 else 1 + self.extra.items.len;
    }

    pub fn input(self: *const Edit, i: usize) usize {
        return if (i == 0) self.from else self.extra.items[i - 1];
    }
};
pub const Step = enum { switch_branch, backup, apply };
pub const steps = [_]Step{ .backup, .switch_branch, .apply };
pub const Error = error{
    SameCommit,
    MissingLocalBranch,
    AmbiguousBranch,
    PickMerge,
    InvalidGitLog,
    DuplicateStep,
    PlanFull,
    RebaseAfterEdit,
    InvalidBranch,
    ExistingBranch,
    BranchInUse,
    MissingBranchStep,
    IncompleteMerge,
    DuplicateInput,
    OutOfMemory,
};
pub const Branch = struct { name: []const u8, oid: []const u8 };

kind: Kind,
branch: Branch = .{ .name = "", .oid = "" },
graph: *const Graph,
first: usize = none,
extra: []const usize = &.{},
pending_branch: bool = false,
switch_branch: bool = false,
ready: bool = true,

pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name[0] == '-' or name[name.len - 1] == '.' or
        std.mem.eql(u8, name, "@") or std.ascii.eqlIgnoreCase(name, "HEAD") or
        !std.unicode.utf8ValidateSlice(name) or std.mem.find(u8, name, "..") != null or
        std.mem.find(u8, name, "@{") != null) return false;
    for (name) |ch| {
        if (ch <= ' ' or ch == 127 or std.mem.findScalar(u8, "~^:?*[\\", ch) != null) return false;
    }
    var components = std.mem.splitScalar(u8, name, '/');
    while (components.next()) |part| {
        if (part.len == 0 or part[0] == '.' or std.mem.endsWith(u8, part, ".lock")) return false;
    }
    return true;
}

/// Prefer the checked-out branch when several refs share a tip.
pub fn local(row: *const Graph.Node) Error!?Branch {
    var name: ?[]const u8 = null;
    for (row.refs) |ref| {
        if (ref.kind == .current) return .{ .name = ref.name, .oid = row.commit.oid };
        if (ref.kind != .local) continue;
        if (name != null) return error.AmbiguousBranch;
        name = ref.name;
    }
    return .{ .name = name orelse return null, .oid = row.commit.oid };
}

pub fn sourceCount(self: Plan) usize {
    return if (self.first == none) 0 else 1 + self.extra.len;
}

pub fn source(self: Plan, i: usize) *const Graph.Node {
    return &self.graph.nodes[if (i == 0) self.first else self.extra[i - 1]];
}

pub fn resolve(g: *const Graph, repo: *const model.Status, edit: Edit) Error!Plan {
    var plan: Plan = .{ .kind = edit.kind, .graph = g };
    if (edit.kind == .branch) {
        if (edit.from >= g.nodes.len or !model.validOid(g.nodes[edit.from].commit.oid)) return error.InvalidGitLog;
        if (!validName(edit.name)) return error.InvalidBranch;
        plan.branch = .{ .name = edit.name, .oid = g.nodes[edit.from].commit.oid };
        plan.first = edit.from;
        return plan;
    }
    const rebase = edit.kind == .rebase;
    const owner = if (rebase) edit.from else edit.to;
    plan.first = if (rebase) edit.to else edit.from;
    plan.extra = edit.extra.items;
    if (edit.kind != .merge) {
        if (plan.extra.len != 0 or (rebase and edit.name.len != 0)) return error.InvalidGitLog;
        if (edit.from != none and edit.from == edit.to) return error.SameCommit;
    }
    if (owner != none) {
        if (owner >= g.nodes.len) return error.InvalidGitLog;
        plan.pending_branch = edit.name.len > 0;
        plan.branch = if (plan.pending_branch)
            .{ .name = edit.name, .oid = g.nodes[owner].commit.oid }
        else
            try local(&g.nodes[owner]) orelse return error.MissingLocalBranch;
        if (!validName(plan.branch.name) or !model.validOid(plan.branch.oid)) return error.InvalidGitLog;
        plan.switch_branch = repo.detached or !std.mem.eql(u8, repo.branch, plan.branch.name);
    }
    var distinct_source = false;
    for (0..plan.sourceCount()) |i| {
        const index = if (i == 0) plan.first else plan.extra[i - 1];
        if (index >= g.nodes.len or !model.validOid(g.nodes[index].commit.oid)) return error.InvalidGitLog;
        if (edit.kind == .pick and g.nodes[index].merge()) return error.PickMerge;
        if (index != owner) distinct_source = true;
    }
    plan.ready = owner != none and distinct_source;
    return plan;
}

pub fn backupName(self: Plan, a: Allocator) ![]const u8 {
    return std.fmt.allocPrint(a, "zide/backup-{s}", .{self.branch.oid[0..12]});
}

fn mergeArguments(self: Plan, a: Allocator) ![]const []const u8 {
    const args = try a.alloc([]const u8, 4 + self.sourceCount());
    args[0] = "merge";
    args[1] = "--no-edit";
    args[2] = "--no-autostash";
    var n: usize = 3;
    if (self.sourceCount() > 1) {
        args[n] = "--no-ff";
        n += 1;
    }
    for (0..self.sourceCount()) |i| {
        const oid = self.source(i).commit.oid;
        if (std.mem.eql(u8, oid, self.branch.oid)) continue;
        args[n] = oid;
        n += 1;
    }
    return args[0..n];
}

/// The allocator belongs to a short-lived worker or a single UI frame.
pub fn arguments(self: Plan, a: Allocator, step: Step) !?[]const []const u8 {
    if (!self.ready) return error.IncompleteMerge;
    const args: []const []const u8 = switch (step) {
        .switch_branch => if (self.switch_branch) &.{ "switch", "--no-guess", "--", self.branch.name } else return null,
        .backup => if (self.kind == .rebase) &.{ "branch", "--no-track", try self.backupName(a), self.branch.oid } else return null,
        .apply => switch (self.kind) {
            .branch => &.{ "branch", "--no-track", self.branch.name, self.branch.oid },
            .merge => return try self.mergeArguments(a),
            .pick => &.{ "cherry-pick", self.source(0).commit.oid },
            .rebase => &.{ "-c", "rebase.updateRefs=false", "rebase", "--rebase-merges", "--no-autostash", self.source(0).commit.oid },
        },
    };
    return try a.dupe([]const u8, args);
}

/// PowerShell-safe display, including quotes in valid Git branch names.
pub fn formatCommand(a: Allocator, args: []const []const u8) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(a);
    try text.appendSlice(a, "git");
    for (args) |arg| {
        try text.append(a, ' ');
        const quoted = for (arg) |ch| {
            if (!std.ascii.isAlphanumeric(ch) and std.mem.findScalar(u8, "./_-=", ch) == null) break true;
        } else arg.len == 0;
        if (quoted) try text.append(a, '\'');
        for (arg) |ch| {
            try text.append(a, ch);
            if (ch == '\'') try text.append(a, ch);
        }
        if (quoted) try text.append(a, '\'');
    }
    return text.toOwnedSlice(a);
}
