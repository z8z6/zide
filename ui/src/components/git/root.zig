//! Reusable, retained local Git panel. The host owns its lifecycle and routes
//! input through Action. No editor types, global application state, or shell.
const std = @import("std");
const ui = @import("../controls.zig");
const TextField = @import("../text_field.zig");
const i18n = @import("../../i18n.zig");
const model = @import("model.zig");
const drawing = @import("paint.zig");
const Panel = @This();
const Allocator = std.mem.Allocator;
const Io = std.Io;
pub const Local = @import("local.zig");
pub const Blame = @import("blame.zig");
pub const Merge = @import("merge/root.zig");
pub const Status = model.Status;
pub const Preview = model.Preview;
pub const Group = model.Group;
pub const File = model.File;
pub const Commit = model.Commit;
pub const history_page_size = model.history_page_size;
pub const history_row_height: f32 = 42;
pub const Row = model.Row;
pub const Graph = @import("graph.zig");
pub const Plan = @import("plan.zig");
pub const Canvas = @import("canvas.zig");
pub const Tab = enum { changes, history, graph };
const Operation = Local.Operation;
const Task = Local.Task;

pub const Action = union(enum) {
    merge: Merge.Action,
    refresh,
    changes,
    history,
    graph,
    graph_scope,
    graph_head,
    graph_more,
    graph_canvas,
    graph_pan,
    graph_fit,
    graph_in,
    graph_out,
    graph_card: usize,
    graph_pin: usize,
    new_node: Plan.Kind,
    menu_node: Plan.Kind,
    toggle_palette,
    close_node_menu,
    locate_branch: usize,
    branch_name,
    create_branch,
    cancel_branch,
    step_card: usize,
    step_output: usize,
    disconnect: struct { step: usize, input: usize },
    run_plan: u64,
    clear_plan,
    clear_issue,
    plan_select: usize,
    plan_up,
    plan_down,
    remove_step,
    command_info,
    lane_left,
    lane_right,
    choose_node: usize,
    message,
    commit,
    confirm_commit,
    cancel_commit,
    back,
    select: usize,
    choose_commit: usize,
    open: usize,
    stage: usize,
    unstage: usize,
    collapse: Group,
    scroll_left,
    scroll_right,
    dismiss,
    pub fn focusable(self: Action) bool {
        return switch (self) {
            .merge => |m| m != .editor and m != .focus,
            .message, .branch_name, .graph_pan, .graph_card, .graph_pin, .step_card, .step_output, .command_info => false,
            else => true,
        };
    }
};
pub fn identity(item: Action) Action {
    return item;
}
pub fn tr(zh: []const u8, en: []const u8) []const u8 {
    if (i18n.language() == .zh) return zh;
    const value = i18n.text(zh);
    return if (std.mem.eql(u8, value, zh)) en else value;
}

notifier: ?@import("../notifications.zig").Sink = null,
root: ?[]const u8 = null,
active: ?*Task = null,
repo: ?*Task = null,
topology: ?*Task = null,
detail: ?*Task = null,
problem: ?*Task = null,
merge_job: ?*Task = null,
merge_open: bool = false,
/// Consumed by the host to bring a conflict to the foreground exactly once.
reveal_merge: bool = false,
merge_finished: ?Merge.Operation = null,
merge_blocked: bool = false,
pending: ?Operation = null,
pending_index: usize = 0,
/// A scroll can reach the bottom before the selected commit's diff arrives.
/// Coalesce those gestures without replacing the higher-priority preview.
history_requested: bool = false,
visible: bool = false,
switching: bool = false,
tab: Tab = .changes,
selected: ?usize = null,
chosen: ?usize = null,
scope: Graph.Scope = .all,
current_node: ?usize = null,
lane_first: usize = 0,
lane_count: usize = 0,
graph_first: usize = 0,
reveal_node: bool = false,
canvas: Canvas = .{},
plan_progress: usize = 0,
edit_failed: bool = false,
list_first: usize = 0,
diff_first: usize = 0,
diff_column: usize = 0,
collapsed: std.EnumSet(Group) = .empty,
list_bounds: ui.Rect = .{},
diff_bounds: ui.Rect = .{},
message_bounds: ui.Rect = .{},
branch_bounds: ui.Rect = .{},
branch_base: ?usize = null,
branch_position: ?ui.Point = null,
branch_field: TextField = .{ .max_bytes = 240 },
compact: bool = false,
show_detail: bool = false,
field: TextField = .{ .max_bytes = 4096 },
focused: bool = false,
confirming: bool = false,
committed: bool = false,

pub fn deinit(self: *Panel, a: Allocator, io: Io) void {
    _ = io;
    self.reset(a);
    self.field.deinit(a);
    self.* = .{};
}

fn discard(slot: *?*Task) void {
    if (slot.*) |job| job.destroy();
    slot.* = null;
}
fn reset(self: *Panel, a: Allocator) void {
    // Requests borrow immutable file/commit metadata from repo. Always join
    // the worker before dropping the snapshot or changing working trees.
    discard(&self.active);
    discard(&self.merge_job);
    discard(&self.problem);
    discard(&self.detail);
    discard(&self.topology);
    discard(&self.repo);
    self.canvas.deinit(a);
    self.branch_field.deinit(a);
    if (self.root) |root| a.free(root);
    self.field.bytes.clearRetainingCapacity();
    self.* = .{ .notifier = self.notifier, .field = .{ .bytes = self.field.bytes, .max_bytes = 4096 } };
}
pub fn status(self: *const Panel) ?*const Status {
    if (self.switching) return null;
    const task = self.repo orelse return null;
    return if (task.status) |*view| view else null;
}
pub fn preview(self: *const Panel) ?*const Preview {
    if (self.switching) return null;
    const task = self.detail orelse return null;
    return if (task.preview) |*view| view else null;
}
pub fn mergeSession(self: *Panel) ?*Merge {
    if (self.switching or !self.merge_open) return null;
    const job = self.merge_job orelse return null;
    return if (job.merge) |*session| session else null;
}
pub fn graph(self: *const Panel) ?*const Graph {
    if (self.switching) return null;
    const task = self.topology orelse return null;
    return if (task.graph) |*snapshot| snapshot else null;
}
pub fn graphCommit(self: *const Panel) ?model.Commit {
    const data = self.graph() orelse return null;
    const i = self.current_node orelse return null;
    if (i >= data.nodes.len) return null;
    return data.nodes[i].commit;
}
pub fn loading(self: *const Panel) bool {
    return self.active != null or self.pending != null or self.history_requested;
}
pub fn loadingHistory(self: *const Panel) bool {
    return self.history_requested or self.pending == .history_page or
        (self.active != null and self.active.?.req.op == .history_page);
}
pub fn mutating(self: *const Panel) bool {
    if (self.pending) |op| return op.writes();
    return if (self.active) |task| task.req.op.writes() else false;
}
pub fn caption(zh: []const u8, en: []const u8) i18n.Message {
    const value = i18n.caption(zh);
    return if (std.mem.eql(u8, value.en, zh)) .{ .zh = zh, .en = en } else value;
}

pub fn errorMessage(self: *const Panel) ?[]const u8 {
    const message = self.errorCaption() orelse return null;
    return message.text(i18n.language());
}

fn errorCaption(self: *const Panel) ?i18n.Message {
    if (self.switching) return null;
    const task = self.problem orelse if (self.edit_failed) self.repo orelse return null else return null;
    if (task.edit_error != null and task.status != null and task.status.?.count(.conflicted) > 0)
        return caption("执行计划因冲突暂停，选择冲突文件进行合并", "Plan stopped on conflicts. Select a conflicted file to merge.");
    const err: anyerror = task.failure orelse (task.edit_error orelse return null);
    return switch (err) {
        error.NotGitRepository => caption("此文件夹不是 Git 仓库", "This folder is not a Git working tree"),
        error.GitNotFound => caption("未找到 Git，请检查 PATH 或 ZIDE_GIT_EXE", "Git not found. Check PATH or ZIDE_GIT_EXE"),
        error.InvalidGitPath => caption("Git 返回了不支持的文件路径", "Unsupported Git path"),
        error.StreamTooLong => caption("Git 输出超出预览上限", "Git output exceeds the preview limit"),
        error.Timeout => caption("Git 操作超时", "Git operation timed out"),
        error.StaleGitIndex => caption("仓库已变化，请刷新后重试", "Repository changed. Refresh and try again"),
        error.MergeBinary => caption("二进制或非 UTF-8 文件，请在 Git 中手动解决", "Binary or non-UTF-8 file. Resolve this conflict in Git."),
        error.MergeTooLarge => caption("文件超过合并限制，请在 Git 中手动解决", "File exceeds merge limits. Resolve this conflict in Git."),
        error.MergeUnsupported => caption("删除、文件模式或链接冲突，请在 Git 中手动解决", "Deletion, mode or link conflict. Resolve this conflict in Git."),
        error.MergeFileChanged => caption("磁盘文件已变化，未覆盖。请重新载入", "File changed on disk. Nothing overwritten. Reload to review."),
        error.MergeStageFailed => caption("结果已写入，暂存失败。请检查 Git 状态", "Result written, but staging failed. Check Git status."),
        error.UnresolvedConflict => caption("仍有未解决的冲突或冲突标记", "Unresolved blocks or conflict markers remain"),
        error.InvalidBranch => caption("分支名称无效", "Invalid branch name"),
        error.ExistingBranch => caption("本地分支已存在或名称冲突", "Local branch already exists or conflicts with an existing name"),
        error.GitBackupExists => caption("备份分支已存在，请在终端检查后重试", "Backup branch already exists. Inspect it in a terminal first."),
        error.DirtyWorkTree => caption("工作区有未提交的改动，未执行操作", "Working tree changed. No operation performed."),
        error.GitOperationInProgress => caption("当前有未完成的 Git 操作，请先在终端处理", "Finish the existing Git operation in a terminal first"),
        else => i18n.caption(if (task.diagnostic.len > 0) task.diagnostic else @errorName(err)),
    };
}

pub fn mergeComplete(op: Merge.Operation) i18n.Message {
    return switch (op) {
            .rebase => caption("冲突已解决并暂存。下一步在终端执行 git rebase --continue", "Resolved and staged. Run git rebase --continue in a terminal."),
            .pick => caption("冲突已解决并暂存。下一步在终端执行 git cherry-pick --continue", "Resolved and staged. Run git cherry-pick --continue in a terminal."),
            .revert => caption("冲突已解决并暂存。下一步在终端执行 git revert --continue", "Resolved and staged. Run git revert --continue in a terminal."),
            .merge => caption("冲突已解决并暂存。检查结果后提交，或在终端执行 git merge --continue", "Resolved and staged. Review and commit, or run git merge --continue."),
            .other => caption("冲突已解决并暂存，请检查更改", "Resolved and staged. Review your changes."),
    };
}

pub fn mergeIssue(issue: anyerror) i18n.Message {
    return switch (issue) {
        error.UnresolvedConflict => caption("请先清除中栏中的冲突标记", "Remove remaining conflict markers from the result"),
        error.MergeBinary, error.MergeTooLarge => caption("只能输入 4 MiB 以内的 UTF-8 文本", "Only UTF-8 text up to 4 MiB is supported"),
        else => i18n.caption(@errorName(issue)),
    };
}

/// Dispatch interaction failures once, before a second event or paint can
/// replace them. Without a host sink the panel retains its inline feedback.
fn deliverIssues(self: *Panel) void {
    const sink = self.notifier orelse return;
    if (self.canvas.issue) |issue| {
        self.canvas.issue = null;
        sink.send(true, Canvas.issueCaption(issue));
    }
    if (self.mergeSession()) |session| if (session.issue) |issue| {
        session.issue = null;
        sink.send(true, mergeIssue(issue));
    };
}

fn queue(self: *Panel, op: Operation, index: usize) void {
    if (op == .refresh or op.writes()) self.history_requested = false;
    self.pending = op;
    self.pending_index = index;
    self.committed = false;
    discard(&self.problem);
}
fn requestPreview(self: *Panel) void {
    discard(&self.detail);
    discard(&self.problem);
    self.diff_first = 0;
    self.diff_column = 0;
    if (self.pending) |op| {
        if (op.isPreview()) self.pending = null;
    }
    switch (self.tab) {
        .changes => if (self.selected) |i| self.queue(.file, i),
        .history => if (self.chosen) |i| self.queue(.details, i),
        .graph => {
            if (self.graph() == null or self.graph().?.scope != self.scope) {
                self.queue(.graph, Graph.initial_limit);
            } else if (self.show_detail) {
                if (self.current_node) |i| self.queue(.node, i);
            }
        },
    }
}
fn adoptGraph(self: *Panel, task: *Task) void {
    self.closeBranch();
    self.closeMenu();
    const data = &task.graph.?;
    const old = self.graphCommit();
    const kept = if (old) |entry| data.find(entry.oid) else null;
    self.current_node = if (self.canvas.notice) data.head else kept orelse data.head orelse if (data.nodes.len != 0) @as(usize, 0) else null;
    self.canvas.grab = null;
    if (self.graph()) |previous| {
        self.canvas.plan.rebind(previous, data, self.status().?) catch {
            self.canvas.plan.clear();
            self.canvas.issue = error.InvalidGitLog;
        };
    }
    if (kept == null) {
        self.show_detail = false;
        self.list_first = 0;
        self.lane_first = 0;
    }
    discard(&self.detail);
    discard(&self.topology);
    self.topology = task;
    self.requestPreview();
}
fn adopt(self: *Panel, task: *Task) void {
    if (task.req.op == .conflict) {
        discard(&self.merge_job);
        self.merge_job = task;
        self.focused = true;
        return;
    }
    if (task.req.op == .graph) return self.adoptGraph(task);
    if (task.req.op.isPreview() and task.req.op != .probe) {
        discard(&self.detail);
        self.detail = task;
        return;
    }
    const next = &task.status.?;
    self.history_requested = false;
    if (self.tab == .history) self.list_first = 0;
    const resolving = task.req.op == .resolve;
    const previous = self.status();
    const open_conflict = next.count(.conflicted) != 0 and
        (self.merge_open or task.req.op == .edit or previous == null or previous.?.count(.conflicted) == 0 or !std.mem.eql(u8, previous.?.records, next.records));
    if (open_conflict) {
        self.tab = .changes;
        self.closeBranch();
    }
    self.merge_finished = if (resolving and !open_conflict) if (self.mergeSession()) |s| s.doc.source.operation else null else null;
    self.merge_open = false;
    self.merge_blocked = false;
    discard(&self.merge_job);
    self.canvas.grab = null;
    self.canvas.issue = null;
    if (task.req.op == .edit or self.tab != .graph) self.canvas.plan.clear();
    self.canvas.notice = task.req.op == .edit and task.edit_error == null;
    self.edit_failed = task.edit_error != null;
    const old = self.status();
    var selected: ?usize = null;
    var chosen: ?usize = null;
    if (old) |prior| {
        if (self.selected) |i| {
            const file = prior.files[i];
            selected = next.find(file.path, file.group);
            if (selected == null) for (next.files, 0..) |item, index| {
                if (std.mem.eql(u8, item.path, file.path)) {
                    selected = index;
                    break;
                }
            };
        }
        if (self.chosen) |i| {
            const oid = prior.history[i].oid;
            for (next.history, 0..) |item, index| {
                if (std.mem.eql(u8, item.oid, oid)) {
                    chosen = index;
                    break;
                }
            }
        }
    }
    self.selected = selected orelse if (next.files.len == 0) null else @min(self.selected orelse 0, next.files.len - 1);
    self.chosen = chosen orelse if (next.history.len == 0) null else @as(usize, 0);
    if (task.committed) {
        self.field.bytes.clearRetainingCapacity();
        self.field.caret = 0;
        self.field.anchor = 0;
        self.field.first = 0;
        self.chosen = if (next.history.len == 0) null else 0;
    }
    self.confirming = false;
    discard(&self.detail);
    if (self.tab != .graph) {
        discard(&self.topology);
        self.current_node = null;
        self.graph_first = 0;
        self.lane_first = 0;
    }
    discard(&self.repo);
    self.repo = task;
    if (self.notifier) |sink| {
        if (self.edit_failed) {
            if (self.errorCaption()) |message| sink.send(true, message);
        } else if (self.merge_finished) |op| {
            sink.send(false, mergeComplete(op));
        } else if (task.committed) {
            sink.send(false, caption("已提交", "Committed"));
        } else if (self.canvas.notice) {
            sink.send(false, caption("计划执行完成，已刷新分支图", "Plan completed. Graph refreshed."));
        }
    }
    if (open_conflict) {
        const count = next.count(.conflicted);
        self.openMerge(if (resolving) @min(task.req.index, count - 1) else if (self.selected.? < count) self.selected.? else 0);
        return;
    }
    if (resolving) self.blur();
    if (self.tab == .graph) {
        // Reset an expanded graph on a fresh read, but keep older nodes
        // needed to rebind a pending plan or finish a Git operation.
        const previous_limit = if (self.graph()) |g| g.limit else Graph.initial_limit;
        const reset_limit = task.req.op == .refresh and self.canvas.plan.count == 0;
        self.queue(.graph, if (reset_limit) Graph.initial_limit else previous_limit);
    } else self.requestPreview();
    self.committed = task.committed;
}

fn isSameRoot(self: *const Panel, requested: ?[]const u8) bool {
    if (self.root) |current| return std.mem.eql(u8, current, requested orelse return false);
    return requested == null;
}
fn expectsPreview(self: *const Panel, req: Local.Request) bool {
    if (req.op == .history_page) {
        const status_now = self.status() orelse return false;
        return self.visible and self.tab == .history and req.repo == status_now and req.index == status_now.history.len and
            (self.pending == null or self.pending == .details);
    }
    if (self.pending != null) return false;
    if (req.op == .probe) return true;
    return switch (self.tab) {
        .changes => req.op == .file and self.selected == req.index,
        .history => req.op == .details and self.chosen == req.index,
        .graph => switch (req.op) {
            .graph => self.scope == req.scope,
            .node => self.show_detail and self.current_node == req.index and self.graph() == req.graph,
            else => false,
        },
    };
}

/// Call once per tick, including hidden panels. All Git I/O runs off the UI
/// thread. Only the newest selection is queued when the user clicks rapidly.
/// A null directory denotes an unsupported or disconnected workspace.
pub fn poll(self: *Panel, a: Allocator, io: Io, env: *const std.process.Environ.Map, directory: ?[]const u8, visible: bool) !bool {
    defer self.deliverIssues();
    var changed = false;
    if (!self.isSameRoot(directory)) {
        if (self.active) |task| if (!task.done.isSet()) {
            const first = !self.switching;
            self.switching = true;
            self.blur();
            return first;
        };
        self.reset(a);
        if (directory) |root| self.root = try a.dupe(u8, root);
        changed = true;
    }
    self.switching = false;
    const opened = visible and !self.visible;
    self.visible = visible;
    if (!visible or self.tab != .history) self.history_requested = false;
    if (!visible) {
        self.closeMenu();
        self.blur();
        self.canvas.grab = null;
    }
    const root = self.root orelse return changed;
    // A preview or page from the previous visit can still be running.
    // Record the refresh before returning to wait for that worker.
    if (opened and !self.merge_open and !self.busy()) self.queue(.refresh, 0);
    if (self.active) |task| {
        if (!task.done.isSet()) {
            const progress = task.completed.load(.acquire);
            if (progress != self.plan_progress) {
                self.plan_progress = progress;
                return true;
            }
            return changed;
        }
        task.join();
        self.plan_progress = task.completed.load(.acquire);
        self.active = null;
        changed = true;
        if (task.req.op == .probe and (task.failure != null or task.status == null or task.status.?.count(.conflicted) == 0)) {
            // A background check must never replace a displayed graph, a
            // commit draft or a diagnostic with an empty status.
            task.destroy();
            if (visible and self.repo == null and self.pending == null) self.queue(.refresh, 0);
        } else if (task.req.op.isPreview() and !self.expectsPreview(task.req)) {
            task.destroy();
        } else if (task.failure != null) {
            discard(&self.problem);
            self.problem = task;
            if (task.failure.? != error.NotGitRepository) {
                if (self.notifier) |sink| if (self.errorCaption()) |message| sink.send(true, message);
            }
            self.confirming = false;
            if (task.req.op.writes() and task.req.op != .resolve) {
                // A successful commit followed by a failed read must not be
                // submitted again against an obsolete index.
                discard(&self.detail);
                discard(&self.topology);
                discard(&self.repo);
                self.current_node = null;
                self.selected = null;
                self.chosen = null;
                if (task.committed) try self.field.set(a, "");
            }
        } else if (task.req.op == .history_page) {
            defer task.destroy();
            try self.repo.?.appendHistory(task.page);
        } else self.adopt(task);
    }
    if (self.history_requested and self.pending == null) {
        self.history_requested = false;
        if (self.status()) |current| {
            if (current.history_more) self.queue(.history_page, current.history.len);
        }
    }
    if (self.pending) |op| {
        const request = Local.Request{
            .op = op,
            .root = root,
            .repo = self.status(),
            .index = self.pending_index,
            .graph = if (op == .node or op == .edit) self.graph() else null,
            .scope = self.scope,
            .plan = if (op == .edit) &self.canvas.plan else null,
            .message = if (op == .commit) self.field.value() else "",
            .resolution = if (op == .resolve) self.mergeSession() else null,
        };
        self.pending = null;
        self.plan_progress = 0;
        self.active = try Task.start(a, io, env, request);
        changed = true;
    }
    return changed;
}

/// Hosts with an index watcher can detect conflicts created in a terminal
/// without opening the panel or repeatedly scanning the working tree.
pub fn checkConflicts(self: *Panel) void {
    if (self.root == null or self.merge_open or self.loading() or self.switching) return;
    self.pending = .probe;
    self.pending_index = 0;
}

fn openMerge(self: *Panel, index: usize) void {
    self.tab = .changes;
    self.selected = index;
    self.merge_open = true;
    self.reveal_merge = true;
    self.merge_blocked = false;
    self.confirming = false;
    self.canvas.grab = null;
    self.focused = true;
    discard(&self.detail);
    discard(&self.merge_job);
    self.queue(.conflict, index);
}

fn mergeCommand(self: *Panel, command: Merge.Command) void {
    const repo = self.status() orelse return;
    const count = repo.count(.conflicted);
    if (count == 0) return;
    switch (command) {
        .back => {
            self.blur();
            self.merge_open = false;
            self.reveal_merge = false;
            self.show_detail = false;
            discard(&self.merge_job);
            self.requestPreview();
        },
        .reload => self.queue(.refresh, 0),
        .previous_file, .next_file => self.openMerge((self.selected.? + (if (command == .next_file) @as(usize, 1) else count - 1)) % count),
    }
}

fn mergeAction(self: *Panel, action: Merge.Action) void {
    const session = self.mergeSession();
    if (session) |s| if (s.confirming) |pending| {
        s.confirming = null;
        if (action == .confirm) self.mergeCommand(pending);
        return;
    };
    switch (action) {
        .back, .reload, .previous_file, .next_file => {
            const command: Merge.Command = switch (action) {
                .back => .back,
                .reload => .reload,
                .previous_file => .previous_file,
                .next_file => .next_file,
                else => unreachable,
            };
            if (session) |s| if (s.edited) {
                s.confirming = command;
                return;
            };
            self.mergeCommand(command);
        },
        .apply => {
            const s = session orelse return;
            if (!self.merge_blocked and s.canApply()) self.queue(.resolve, self.selected.?);
        },
        else => if (session) |s| {
            s.action(action) catch |err| {
                s.issue = err;
            };
        },
    }
}

pub fn canCommit(self: *const Panel) bool {
    const repo = self.status() orelse return false;
    return !self.mutating() and repo.count(.staged) > 0 and repo.count(.conflicted) == 0 and
        std.mem.trim(u8, self.field.value(), " \t\r\n").len > 0;
}
fn busy(self: *const Panel) bool {
    if (self.switching) return true;
    if (self.pending) |op| return !op.isPreview();
    return if (self.active) |task| !task.req.op.isPreview() else false;
}
/// Returned absolute paths borrow the current status. Consume them before
/// the next poll, or copy them if dispatching the request to another thread.
pub fn activate(self: *Panel, action: Action, double_click: bool) ?[]const u8 {
    defer self.deliverIssues();
    if (self.merge_open) {
        if (!self.busy() and action == .merge) self.mergeAction(action.merge);
        return null;
    }
    if (action != .message and action != .branch_name) self.blur();
    if (self.root == null or self.busy()) return null;
    if (action != .confirm_commit and action != .commit) self.confirming = false;
    if (action == .refresh) {
        self.canvas.grab = null;
        self.queue(.refresh, 0);
        return null;
    }
    const repo = self.status() orelse return null;
    switch (action) {
        .merge => return null,
        .changes, .history, .graph => {
            self.canvas.grab = null;
            self.closeBranch();
            const tab: Tab = switch (action) {
                .history => .history,
                .graph => .graph,
                else => .changes,
            };
            self.show_detail = false;
            if (self.tab == tab) return null;
            self.history_requested = false;
            if (self.tab == .graph) self.graph_first = self.list_first;
            self.tab = tab;
            self.list_first = if (tab == .graph) self.graph_first else 0;
            self.requestPreview();
        },
        .graph_canvas, .graph_fit, .graph_in, .graph_out, .clear_plan, .clear_issue, .plan_select, .plan_up, .plan_down, .remove_step, .run_plan, .new_node, .menu_node, .toggle_palette, .close_node_menu, .locate_branch, .branch_name, .create_branch, .cancel_branch, .disconnect => {
            if (self.tab != .graph) return null;
            const g = self.graph() orelse return null;
            const view = &self.canvas;
            switch (action) {
                .graph_canvas => {
                    self.closeBranch();
                    view.grab = null;
                    view.enabled = !view.enabled;
                    self.show_detail = false;
                    self.reveal_node = !view.enabled;
                    self.requestPreview();
                },
                .graph_fit => view.fit(g),
                .graph_in, .graph_out => view.magnify(.{ .x = ui.cx(view.bounds), .y = ui.cy(view.bounds) }, if (action == .graph_in) 1.15 else 1.0 / 1.15),
                .toggle_palette => view.palette.collapsed = !view.palette.collapsed,
                .close_node_menu => self.closeMenu(),
                .locate_branch => |i| {
                    if (i >= g.nodes.len) return null;
                    self.current_node = i;
                    self.reveal_node = true;
                    view.center(g, i);
                },
                .new_node => |kind| self.addNode(kind, null),
                .menu_node => |kind| {
                    const menu = view.palette.menu orelse return null;
                    self.addNode(kind, menu.at);
                },
                .branch_name => self.focused = self.branch_base != null,
                .cancel_branch => self.closeBranch(),
                .create_branch => {
                    const base = self.branch_base orelse return null;
                    view.plan.newBranch(self.repo.?.arena.child_allocator, g, repo, base, self.branch_field.value()) catch |err| {
                        view.issue = err;
                        self.focused = true;
                        return null;
                    };
                    if (self.branch_position) |p| view.placeNew(p);
                    self.closeBranch();
                },
                .disconnect => |v| {
                    view.issue = null;
                    view.plan.disconnect(v.step, v.input);
                },
                .clear_plan => _ = view.cancel(),
                .clear_issue => view.issue = null,
                .remove_step => {
                    view.issue = null;
                    view.plan.remove() catch |err| {
                        view.issue = err;
                    };
                },
                .plan_select => |i| if (i < view.plan.count) {
                    view.issue = null;
                    view.plan.selected = i;
                },
                .plan_up, .plan_down => {
                    view.issue = null;
                    view.plan.move(g, repo, action == .plan_up) catch |err| {
                        view.issue = err;
                    };
                },
                .run_plan => |version| {
                    if (!view.enabled or double_click or self.loading() or self.branch_base != null or repo.files.len != 0) return null;
                    if (view.issue != null or view.plan.version != version or view.grab != null) return null;
                    var commands: [Plan.Queue.capacity]Plan = undefined;
                    _ = view.plan.compile(g, repo, &commands) catch return null;
                    self.queue(.edit, 0);
                },
                else => unreachable,
            }
        },
        .command_info, .graph_pin, .graph_card, .graph_pan, .step_output, .step_card => {},
        .graph_scope, .graph_head, .graph_more, .lane_left, .lane_right, .choose_node => {
            if (self.tab != .graph) return null;
            const g = self.graph() orelse return null;
            switch (action) {
                .graph_scope, .graph_head => {
                    self.canvas.grab = null;
                    if (action == .graph_head and g.head != null) {
                        self.current_node = g.head;
                        self.reveal_node = true;
                        if (self.canvas.enabled) self.canvas.center(g, g.head.?);
                        self.requestPreview();
                    } else {
                        self.canvas.scale = 0;
                        if (action == .graph_head) {
                            self.current_node = null;
                            self.reveal_node = true;
                        }
                        self.scope = if (action == .graph_head or g.scope == .all) .current else .all;
                        self.show_detail = false;
                        self.queue(.graph, Graph.initial_limit);
                    }
                },
                .graph_more => if (g.more and g.limit < Graph.max_limit) {
                    self.queue(.graph, @min(g.limit * 2, Graph.max_limit));
                },
                .lane_left => self.lane_first -|= @max(1, self.lane_count / 2),
                .lane_right => self.lane_first = @min(g.lanes -| self.lane_count, self.lane_first + @max(1, self.lane_count / 2)),
                .choose_node => |i| {
                    if (i >= g.nodes.len) return null;
                    self.current_node = i;
                    self.show_detail = true;
                    self.reveal_node = true;
                    self.requestPreview();
                },
                else => unreachable,
            }
        },
        .select, .open, .stage, .unstage => |i| {
            if (i >= repo.files.len) return null;
            const item = repo.files[i];
            if ((action == .select or action == .stage) and item.group == .conflicted) {
                self.openMerge(i);
                return null;
            }
            if (action == .open or (action == .select and double_click)) return if (item.canOpen()) item.absolute else null;
            self.tab = .changes;
            self.selected = i;
            if (action == .select) {
                self.show_detail = true;
                self.requestPreview();
            } else if (action == .stage and item.group != .staged and !item.directory) {
                self.queue(.stage, i);
            } else if (action == .unstage and item.group == .staged) {
                self.queue(.unstage, i);
            }
        },
        .choose_commit => |i| {
            if (i >= repo.history.len) return null;
            self.tab = .history;
            self.chosen = i;
            self.show_detail = true;
            self.requestPreview();
        },
        .message => self.focused = true,
        .commit => self.confirming = self.canCommit(),
        .confirm_commit => {
            if (self.confirming and self.canCommit()) self.queue(.commit, 0);
            self.confirming = false;
        },
        .cancel_commit => self.confirming = false,
        .back => {
            self.show_detail = false;
            if (self.tab == .graph) self.requestPreview();
        },
        .collapse => |group| self.collapsed.toggle(group),
        .scroll_left => self.diff_column -|= 16,
        .scroll_right => if (self.preview()) |patch| {
            self.diff_column = @min(self.diff_column +| 16, patch.max_columns -| 1);
        },
        .dismiss => {
            self.edit_failed = false;
            self.merge_finished = null;
            discard(&self.problem);
        },
        .refresh => unreachable,
    }
    return null;
}
pub fn wheel(self: *Panel, p: ui.Point, delta: f32) void {
    if (self.mutating() or self.canvas.palette.menu != null) return;
    if (self.merge_open) {
        if (self.mergeSession()) |session| session.wheel(delta);
        return;
    }
    if (self.tab == .graph and self.canvas.enabled and self.canvas.palette.list.contains(p)) {
        const first = &self.canvas.palette.first;
        if (delta < 0) first.* -|= 2 else first.* +|= 2;
        return;
    }
    if (self.tab == .graph and self.canvas.enabled and self.canvas.inspector.contains(p) and self.canvas.plan.count > 0) {
        const plan = &self.canvas.plan;
        plan.selected = if (delta < 0) plan.selected -| 1 else @min(plan.count - 1, plan.selected + 1);
        return;
    }
    if (self.tab == .graph and self.canvas.enabled and self.canvas.bounds.contains(p)) {
        self.canvas.magnify(p, if (delta > 0) 1.0 / 1.12 else 1.12);
        return;
    }
    const first = if (self.diff_bounds.contains(p)) &self.diff_first else if (self.list_bounds.contains(p)) &self.list_first else return;
    if (delta == 0) return;
    const n = @max(1, ui.index(@abs(delta) * 3));
    if (delta < 0) first.* -|= n else first.* +|= n;
    if (first == &self.list_first and self.tab == .history) {
        const repo = self.status() orelse return;
        const visible_rows = @max(1, ui.index(self.list_bounds.height / history_row_height));
        const bottom = repo.history.len -| visible_rows;
        self.list_first = @min(self.list_first, bottom);
        if (delta > 0 and self.list_first == bottom and repo.history_more and !self.loadingHistory() and !self.busy()) {
            self.history_requested = true;
        }
    }
}
pub fn blur(self: *Panel) void {
    self.focused = false;
}
fn addNode(self: *Panel, kind: Plan.Kind, at: ?ui.Point) void {
    const g = self.graph() orelse return;
    const repo = self.status() orelse return;
    const view = &self.canvas;
    if (self.loading() or !view.enabled or self.tab != .graph) return;
    self.closeMenu();
    self.closeBranch();
    view.issue = null;
    view.notice = false;
    if (kind == .branch) {
        const start = self.current_node orelse g.head orelse return;
        if (start >= g.nodes.len) return;
        self.branch_base = start;
        self.branch_position = at;
        self.focused = true;
    } else {
        view.plan.add(self.repo.?.arena.child_allocator, g, repo, .{ .kind = kind }) catch |err| {
            view.issue = err;
            return;
        };
        if (at) |p| view.placeNew(p);
    }
}

/// Route a secondary click on a card or empty canvas. A clicked commit is
/// also the starting point for "New branch".
pub fn contextMenu(self: *Panel, action: Action, point: ui.Point) bool {
    if (self.tab != .graph or !self.canvas.enabled or self.loading() or !self.canvas.bounds.contains(point)) return false;
    const g = self.graph() orelse return false;
    switch (action) {
        .graph_card, .graph_pin => |i| if (i < g.nodes.len) {
            self.current_node = i;
        },
        else => {},
    }
    self.closeBranch();
    self.canvas.grab = null;
    self.canvas.palette.menu = .{ .at = point };
    self.focused = true;
    return true;
}

pub fn closeMenu(self: *Panel) void {
    if (self.canvas.palette.menu != null) self.blur();
    self.canvas.palette.menu = null;
}

fn closeBranch(self: *Panel) void {
    self.branch_position = null;
    if (self.branch_base != null) {
        self.branch_base = null;
        self.canvas.issue = null;
        self.blur();
    }
    self.branch_field.bytes.clearRetainingCapacity();
    self.branch_field.caret = 0;
    self.branch_field.anchor = 0;
    self.branch_field.first = 0;
}
pub fn hasFocus(self: *const Panel) bool {
    return self.focused and !self.switching;
}
pub fn press(self: *Panel, action: Action, p: ui.Point, shift: bool) void {
    if (self.merge_open) {
        if (self.busy() or action != .merge) return;
        self.focused = true;
        if (self.mergeSession()) |s| {
            s.dragging = action.merge == .editor;
            if (s.dragging) s.pointer(p, shift);
        }
        return;
    }
    if (self.tab == .graph and self.canvas.enabled and !self.loading()) {
        if (self.graph()) |g| self.canvas.press(g, action, p, shift);
    }
    if (action == .branch_name and self.branch_base != null and !self.busy()) {
        self.focused = true;
        self.branch_field.place(p.x - self.branch_bounds.x, shift);
    } else if (action == .message and !self.busy()) {
        self.focused = true;
        self.field.place(p.x - self.message_bounds.x, shift);
    } else self.blur();
}
pub fn drag(self: *Panel, p: ui.Point) void {
    if (self.mergeSession()) |s| {
        if (s.dragging and !self.busy()) s.pointer(p, true);
        return;
    }
    if (self.canvas.grab == null) return;
    if (self.graph()) |g| self.canvas.drag(g, p);
}
pub fn release(self: *Panel, a: Allocator, p: ui.Point) !bool {
    defer self.deliverIssues();
    if (self.mergeSession()) |s| {
        const held = s.dragging;
        s.dragging = false;
        return held;
    }
    if (self.canvas.grab == null) return false;
    defer self.canvas.grab = null;
    if (self.canvas.grab.?.action == .spawn) {
        self.drag(p);
        const held = self.canvas.grab.?;
        if (!held.dragged) return false;
        if (self.canvas.bounds.contains(p)) self.addNode(held.kind, p);
        return true;
    }
    const g = self.graph() orelse return true;
    if (try self.canvas.release(a, g, self.status() orelse return true, p)) |i| self.current_node = i;
    return true;
}
pub fn escape(self: *Panel) bool {
    defer self.deliverIssues();
    if (self.merge_open) {
        if (!self.busy()) self.mergeAction(.back);
        return true;
    }
    if (self.tab != .graph or self.mutating()) return false;
    if (self.canvas.palette.menu != null) {
        self.closeMenu();
        return true;
    }
    if (self.branch_base != null) {
        self.closeBranch();
        return true;
    }
    if (self.canvas.grab != null or self.canvas.issue != null) {
        self.canvas.grab = null;
        self.canvas.issue = null;
        return true;
    }
    if (self.canvas.plan.count > 0) {
        self.canvas.plan.remove() catch |err| {
            self.canvas.issue = err;
        };
        return true;
    }
    return self.canvas.cancel();
}
pub fn key(self: *Panel, a: Allocator, window: anytype, event: anytype) !bool {
    defer self.deliverIssues();
    if (!self.hasFocus()) return false;
    if (event.action == .release) return true;
    if (self.merge_open) {
        if (self.busy()) return true;
        if (event.virtual_key == 0x1b) return self.escape();
        if (self.mergeSession()) |s| {
            if (s.confirming == null) s.key(window, event) catch |err| {
                s.issue = err;
            };
        }
        return true;
    }
    if (self.canvas.palette.menu) |*popup| {
        const nodes = @import("palette.zig").items;
        switch (event.virtual_key) {
            0x1b => self.closeMenu(),
            0x26 => popup.choice = if (popup.choice) |i| (i + nodes.len - 1) % nodes.len else nodes.len - 1,
            0x28 => popup.choice = if (popup.choice) |i| (i + 1) % nodes.len else 0,
            0x0d => self.addNode(nodes[popup.choice orelse 0], popup.at),
            else => {},
        }
        return true;
    }
    if (self.branch_base != null) {
        self.canvas.issue = null;
        switch (event.virtual_key) {
            0x1b => self.closeBranch(),
            0x0d => _ = self.activate(.create_branch, false),
            else => try self.branch_field.key(a, window, event),
        }
        return true;
    }
    switch (event.virtual_key) {
        0x1b => self.blur(),
        0x0d => if (event.modifiers.control) {
            _ = self.activate(.commit, false);
        },
        else => try self.field.key(a, window, event),
    }
    return true;
}
pub fn typeText(self: *Panel, a: Allocator, text: []const u8) !void {
    defer self.deliverIssues();
    if (!self.hasFocus() or self.canvas.palette.menu != null) return;
    if (self.merge_open) {
        if (self.busy() or text.len == 0 or text[0] < 0x20 or text[0] == 0x7f) return;
        if (self.mergeSession()) |s| {
            if (s.confirming == null) s.insert(text) catch |err| {
                s.issue = err;
            };
        }
        return;
    }
    if (self.branch_base != null) {
        self.canvas.issue = null;
        try self.branch_field.insert(a, text);
    } else try self.field.insert(a, text);
}

pub fn paint(self: *Panel, canvas: anytype, bounds: ui.Rect, comptime map: fn (Action) @TypeOf(canvas).ActionType) !void {
    try drawing.paint(self, canvas, bounds, map);
}
