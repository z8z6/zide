//! Local provider. Jobs never call a shell, probe for project tools, or fetch
//! missing objects. Only explicit writes (including graph operations) mutate Git.
const std = @import("std");
const builtin = @import("builtin");
const model = @import("model.zig");
const Graph = @import("graph.zig");
const Plan = @import("plan.zig");
const Merge = @import("merge/root.zig");
const merge_model = @import("merge/model.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Env = std.process.Environ.Map;
const path = std.fs.path;

pub const Operation = enum {
    refresh,
    probe,
    history_page,
    file,
    details,
    graph,
    node,
    edit,
    conflict,
    resolve,
    stage,
    unstage,
    commit,

    pub fn isPreview(self: Operation) bool {
        return self == .file or self == .details or self == .graph or self == .node or self == .probe or self == .history_page;
    }
    pub fn writes(self: Operation) bool {
        return self == .stage or self == .unstage or self == .commit or self == .edit or self == .resolve;
    }
};

/// File and commit metadata borrow the current status. Retain that snapshot
/// until the task completes. The mutable commit message is copied at submit.
pub const Request = struct {
    op: Operation = .refresh,
    root: []const u8,
    repo: ?*const model.Status = null,
    graph: ?*const Graph = null,
    scope: Graph.Scope = .all,
    plan: ?*const Plan.Queue = null,
    index: usize = 0,
    message: []const u8 = "",
    resolution: ?*const Merge = null,
};
pub const Task = struct {
    arena: std.heap.ArenaAllocator,
    io: Io,
    req: Request,
    done: Io.Event = .unset,
    future: ?Io.Future(void) = null,
    failure: ?anyerror = null,
    edit_error: ?anyerror = null,
    completed: std.atomic.Value(usize) = .init(0),
    plan_total: usize = 0,
    diagnostic: []const u8 = "",
    status: ?model.Status = null,
    page: []const model.Commit = &.{},
    history_rows: std.ArrayList(model.Commit) = .empty,
    graph: ?Graph = null,
    preview: ?model.Preview = null,
    committed: bool = false,
    merge: ?Merge = null,
    resolved: ?[]const u8 = null,
    result: ?[]const u8 = null,
    previous: []const u8 = "",

    pub fn start(a: Allocator, io: Io, env: *const Env, request: Request) !*Task {
        const task = try a.create(Task);
        errdefer a.destroy(task);
        task.* = .{ .arena = .init(a), .io = io, .req = request };
        errdefer task.arena.deinit();
        const arena = task.arena.allocator();
        task.req.root = try arena.dupe(u8, request.root);
        task.req.message = try arena.dupe(u8, request.message);
        if (request.op == .resolve) {
            const session = request.resolution orelse return error.GitNotReady;
            if (request.repo == null or request.index >= request.repo.?.files.len or
                !std.mem.eql(u8, session.doc.source.path, request.repo.?.files[request.index].absolute)) return error.StaleGitIndex;
            task.previous = try arena.dupe(u8, session.doc.source.working);
            task.result = try session.encode(arena);
            task.req.resolution = null;
        }
        var child_env = try env.clone(a);
        errdefer child_env.deinit();
        task.future = try io.concurrent(run, .{ task, child_env });
        return task;
    }

    pub fn join(task: *Task) void {
        if (task.future) |*f| f.await(task.io);
        task.future = null;
    }
    pub fn destroy(task: *Task) void {
        const a = task.arena.child_allocator;
        if (task.future) |*f| {
            if (task.req.op.writes()) f.await(task.io) else f.cancel(task.io);
        }
        if (task.merge) |*session| session.deinit();
        task.history_rows.deinit(a);
        task.arena.deinit();
        a.destroy(task);
    }

    /// A page task owns its stdout. Copy just the new rows into the live
    /// snapshot before releasing it, without retaining subprocess buffers or
    /// invalidating a selected commit's independently owned diff.
    pub fn appendHistory(task: *Task, page: []const model.Commit) !void {
        const status = &task.status.?;
        if (page.len > model.history_page_size) return error.InvalidGitLog;
        if (page.len != 0) {
            const a = task.arena.allocator();
            var appended: [model.history_page_size]model.Commit = undefined;
            for (page, appended[0..page.len]) |commit, *dst| {
                dst.* = .{
                    .oid = try a.dupe(u8, commit.oid),
                    .author = try a.dupe(u8, commit.author),
                    .date = try a.dupe(u8, commit.date),
                    .subject = try a.dupe(u8, commit.subject),
                };
            }
            const rows = &task.history_rows;
            try rows.ensureTotalCapacity(task.arena.child_allocator, status.history.len + page.len);
            if (rows.items.len == 0) rows.appendSliceAssumeCapacity(status.history);
            rows.appendSliceAssumeCapacity(appended[0..page.len]);
            status.history = rows.items;
        }
        status.history_more = page.len == model.history_page_size;
    }

    fn run(task: *Task, child_env: Env) void {
        defer task.done.set(task.io);
        var env = child_env;
        defer env.deinit();
        task.execute(&env) catch |err| {
            task.failure = err;
        };
    }

    fn execute(task: *Task, env: *Env) !void {
        const a = task.arena.allocator();
        const request = task.req;
        if (!path.isAbsolute(request.root)) return error.InvalidGitPath;
        const exe = try executable(a, task.io, env);
        try configure(env);
        var cli = Cli{ .a = a, .io = task.io, .env = env, .exe = exe, .cwd = request.root, .diagnostic = &task.diagnostic };
        if (request.op == .probe) {
            cli.cwd = try cli.workTree();
            if ((try cli.command(&.{ "ls-files", "--unmerged", "-z" }, 8 * 1024 * 1024, false)).len > 0) {
                task.status = try cli.snapshot();
            }
            task.req.repo = null;
            return;
        }
        if (request.repo) |repo| {
            cli.cwd = repo.root;
            if (request.op == .history_page) {
                if (!repo.history_more or request.index != repo.history.len) return error.StaleGitIndex;
                task.page = try cli.history(repo.head, request.index);
                return;
            }
            if (request.op == .conflict) {
                const inputs = try cli.readConflict(repo, request.index);
                task.merge = try Merge.init(a, task.arena.child_allocator, inputs);
                task.req.repo = null;
                return;
            }
            if (request.op == .graph) {
                task.graph = try cli.readGraph(repo, request.scope, request.index);
                task.req.repo = null;
                return;
            }
            if (request.op.isPreview()) {
                task.preview = try cli.preview(repo, request);
                return;
            }
            if (request.op == .resolve) {
                task.resolved = try cli.resolveConflict(repo, request.index, task.previous, task.result orelse return error.GitNotReady);
            } else if (request.op == .edit) {
                const queue = request.plan orelse return error.GitNotReady;
                task.plan_total = queue.count;
                task.req.plan = null;
                var storage: [Plan.Queue.capacity]Plan = undefined;
                const actions = try queue.compile(request.graph orelse return error.GitNotReady, repo, &storage);
                // A merge or rebase can stop on conflicts. Always refresh
                // the worktree in that case; never discard or retry changes.
                cli.applyPlan(repo, actions, &task.completed) catch |err| {
                    task.edit_error = err;
                };
            } else if (request.op.writes()) {
                try cli.mutate(repo, request);
                task.committed = request.op == .commit;
            }
        } else if (request.op != .refresh) return error.GitNotReady;
        task.status = try cli.snapshot();
        // A completed status job is independent of the previous snapshot.
        task.req.repo = null;
        task.req.graph = null;
    }
};

fn fileExists(io: Io, file: []const u8) bool {
    const info = Io.Dir.cwd().statFile(io, file, .{}) catch return false;
    return info.kind == .file;
}
/// Never select an executable from the working tree or a relative PATH entry.
pub fn executable(a: Allocator, io: Io, env: *const Env) ![]const u8 {
    if (env.get("ZIDE_GIT_EXE")) |exe| {
        if (!path.isAbsolute(exe) or !fileExists(io, exe)) return error.GitNotFound;
        return exe;
    }
    const windows = builtin.os.tag == .windows;
    var dirs = std.mem.tokenizeScalar(u8, env.get("PATH") orelse "", if (windows) ';' else ':');
    while (dirs.next()) |entry| {
        const folder = std.mem.trim(u8, entry, "\" ");
        if (!path.isAbsolute(folder)) continue;
        const file = try path.join(a, &.{ folder, if (windows) "git.exe" else "git" });
        if (fileExists(io, file)) return file;
    }
    return error.GitNotFound;
}

pub fn configure(env: *Env) !void {
    // Do not inherit a calling shell's repository/index or an injected command.
    for ([_][]const u8{
        "GIT_DIR",              "GIT_WORK_TREE",                    "GIT_INDEX_FILE",        "GIT_COMMON_DIR",    "GIT_NAMESPACE",
        "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_PREFIX",            "GIT_EXTERNAL_DIFF", "GIT_CONFIG_PARAMETERS",
        "GIT_CONFIG_COUNT",     "GIT_EXEC_PATH",                    "GIT_ASKPASS",           "SSH_ASKPASS",       "GIT_GLOB_PATHSPECS",
        "GIT_NOGLOB_PATHSPECS", "GIT_ICASE_PATHSPECS",              "GIT_LITERAL_PATHSPECS",
    }) |name| _ = env.swapRemove(name);
    try env.put("GIT_OPTIONAL_LOCKS", "0");
    try env.put("GIT_TERMINAL_PROMPT", "0");
    try env.put("GIT_NO_LAZY_FETCH", "1");
    try env.put("GIT_LFS_SKIP_SMUDGE", "1");
    try env.put("GIT_PAGER", "cat");
    try env.put("LC_ALL", "C");
}

const Cli = struct {
    a: Allocator,
    io: Io,
    env: *const Env,
    exe: []const u8,
    cwd: []const u8,
    diagnostic: *[]const u8,

    fn command(self: *Cli, args: []const []const u8, limit: usize, accept_diff: bool) ![]const u8 {
        const prefix = [_][]const u8{
            self.exe,                  "--no-pager",              "--literal-pathspecs",
            "-c",                      "core.fsmonitor=false",    "-c",
            "core.quotePath=false",    "-c",                      "color.ui=false",
            "-c",                      "log.showSignature=false", "-c",
            "submodule.recurse=false", "-c",                      "i18n.logOutputEncoding=UTF-8",
        };
        const argv = try std.mem.concat(self.a, []const u8, &.{ &prefix, args });
        const result = try std.process.run(self.a, self.io, .{
            .argv = argv,
            .cwd = .{ .path = self.cwd },
            .environ_map = self.env,
            .create_no_window = true,
            .stdout_limit = .limited(limit),
            .stderr_limit = .limited(128 * 1024),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } },
        });
        const code = switch (result.term) {
            .exited => |value| value,
            else => return error.GitCommandFailed,
        };
        const conflict_count = std.mem.eql(u8, args[0], "merge-file") and code <= 127;
        if (code != 0 and !conflict_count and !(accept_diff and code == 1)) {
            const msg = std.mem.trim(u8, result.stderr, " \r\n\t");
            if (std.unicode.utf8ValidateSlice(msg)) self.diagnostic.* = msg;
            if (std.mem.find(u8, msg, "not a git repository") != null or std.mem.find(u8, msg, "must be run in a work tree") != null)
                return error.NotGitRepository;
            return error.GitCommandFailed;
        }
        return result.stdout;
    }

    fn workTree(self: *Cli) ![]const u8 {
        const raw = try self.command(&.{ "rev-parse", "--show-toplevel" }, 32768, false);
        const path_text = std.mem.trimEnd(u8, raw, "\r\n");
        if (!path.isAbsolute(path_text) or !std.unicode.utf8ValidateSlice(path_text)) return error.InvalidGitPath;
        return path.resolveAlloc(self.a, &.{path_text});
    }
    fn statusBytes(self: *Cli) ![]const u8 {
        return self.command(&.{ "status", "--porcelain=v2", "-z", "--branch", "--ahead-behind", "--untracked-files=all", "--ignore-submodules=dirty", "--renames" }, 8 * 1024 * 1024, false);
    }
    /// Use the immutable OID from porcelain, never the moving HEAD. A page
    /// fetch does not re-read status, earlier summaries or commit diffs.
    fn history(self: *Cli, head: []const u8, offset: usize) ![]const model.Commit {
        if (!model.validOid(head)) return error.InvalidGitLog;
        const count = std.fmt.comptimePrint("--max-count={d}", .{model.history_page_size});
        const skip = try std.fmt.allocPrint(self.a, "--skip={d}", .{offset});
        const log = try self.command(&.{ "log", count, skip, "-z", "--no-decorate", "--no-notes", "--format=%H%x00%an%x00%as%x00%s", head, "--" }, 2 * 1024 * 1024, false);
        return model.parseHistory(self.a, log);
    }

    fn snapshot(self: *Cli) !model.Status {
        self.cwd = try self.workTree();
        var status = try model.parseStatus(self.a, self.cwd, try self.statusBytes());
        if (status.head.len > 0) {
            status.history = try self.history(status.head, 0);
            status.history_more = status.history.len == model.history_page_size;
        }
        return status;
    }
    fn readGraph(self: *Cli, repo: *const model.Status, scope: Graph.Scope, limit: usize) !Graph {
        if (scope == .current and repo.head.len == 0) return .{ .scope = scope, .limit = limit };
        if (limit == 0 or limit > Graph.max_limit) return error.InvalidGitLog;
        const count = try std.fmt.allocPrint(self.a, "{d}", .{limit});
        const format = "--format=%H%x00%P%x00%an%x00%as%x00%s";
        const base = [_][]const u8{ "log", "--topo-order", "-z", "--no-decorate", "--no-notes", "-n", count, format };
        const tips: []const []const u8 = if (scope == .all) &.{ "--branches", "--remotes", "--tags" } else &.{};
        // Keep a detached HEAD in the walk. An unborn branch can still have
        // local tracking refs but no commit named HEAD.
        if (repo.head.len != 0 and !model.validOid(repo.head)) return error.InvalidGitLog;
        const current: []const []const u8 = if (repo.head.len == 0) &.{} else &.{repo.head};
        const argv = try std.mem.concat(self.a, []const u8, &.{ &base, tips, current, &.{"--"} });
        const log = try self.command(argv, 8 * 1024 * 1024, false);
        const names = try self.command(&.{
            "for-each-ref", "--format=%(objectname)%00%(*objectname)%00%(refname)%00%(symref)%00",
            "refs/heads/",  "refs/remotes/",
            "refs/tags/",
        }, 8 * 1024 * 1024, false);
        return Graph.parse(self.a, repo, scope, limit, log, names);
    }

    fn preview(self: *Cli, status: *const model.Status, req: Request) !model.Preview {
        const limit = 3 * 1024 * 1024;
        const flags = [_][]const u8{ "--no-color", "--no-ext-diff", "--no-textconv", "--no-relative", "--ignore-submodules=dirty", "--unified=3" };
        if (req.op == .details or req.op == .node) {
            const oid = if (req.op == .node) blk: {
                const graph = req.graph orelse return error.GitNotReady;
                if (req.index >= graph.nodes.len) return error.GitNotReady;
                break :blk graph.nodes[req.index].commit.oid;
            } else if (req.index < status.history.len) status.history[req.index].oid else return error.GitNotReady;
            if (!model.validOid(oid)) return error.InvalidGitLog;
            const text = try self.command(&(.{"show"} ++ flags ++ .{ "--format=", "--first-parent", oid, "--" }), limit, false);
            return model.parseDiff(self.a, text);
        }
        if (req.index >= status.files.len) return error.GitNotReady;
        const file = status.files[req.index];
        if (file.directory) return .{};
        if (!model.validName(file.path)) return error.InvalidGitPath;
        const args = switch (file.group) {
            .untracked => try self.command(&(.{"diff"} ++ flags ++ .{ "--no-index", "--", "/dev/null", file.path }), limit, true),
            .staged => if (file.original) |old|
                try self.command(&(.{"diff"} ++ flags ++ .{ "--cached", "--", old, file.path }), limit, false)
            else
                try self.command(&(.{"diff"} ++ flags ++ .{ "--cached", "--", file.path }), limit, false),
            // A combined diff has a separate prefix and hunk range per
            // parent. Compare against stage 2 to keep our two-gutter view.
            .conflicted => try self.command(&(.{"diff"} ++ flags ++ .{ "--ours", "--", file.path }), limit, false),
            .modified => try self.command(&(.{"diff"} ++ flags ++ .{ "--", file.path }), limit, false),
        };
        return model.parseDiff(self.a, args);
    }
    fn requireRef(self: *Cli, name: []const u8, oid: []const u8) !void {
        const raw = try self.command(&.{ "rev-parse", "--verify", "--end-of-options", name }, 1024, false);
        if (!std.mem.eql(u8, oid, std.mem.trimEnd(u8, raw, "\r\n"))) return error.StaleGitIndex;
    }

    fn requireClean(self: *Cli) !void {
        const status = try self.command(&.{ "status", "--porcelain=v2", "-z", "--ignore-submodules=none", "--untracked-files=normal" }, 8 * 1024 * 1024, false);
        if (status.len != 0) return error.DirtyWorkTree;
        const git_dir = std.mem.trimEnd(u8, try self.command(&.{ "rev-parse", "--absolute-git-dir" }, 32768, false), "\r\n");
        if (!path.isAbsolute(git_dir)) return error.InvalidGitPath;
        for ([_][]const u8{ "MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-merge", "rebase-apply", "sequencer", "BISECT_LOG" }) |marker| {
            const file = try path.join(self.a, &.{ git_dir, marker });
            _ = Io.Dir.cwd().statFile(self.io, file, .{}) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            return error.GitOperationInProgress;
        }
    }

    fn branchRef(self: *Cli, name: []const u8) ![]const u8 {
        return std.mem.concat(self.a, u8, &.{ "refs/heads/", name });
    }

    fn requireCheckout(self: *Cli, ref: []const u8, oid: []const u8) !void {
        const branch = try self.command(&.{ "symbolic-ref", "--quiet", "HEAD" }, 32768, false);
        if (!std.mem.eql(u8, ref, std.mem.trimEnd(u8, branch, "\r\n"))) return error.StaleGitIndex;
        try self.requireRef("HEAD", oid);
    }

    // If an earlier action advanced this branch, validate its new tip.
    // Source operands are intentionally pinned to the previewed commit IDs.
    fn expected(target: Plan.Branch, actions: []const Plan, tips: []const []const u8) []const u8 {
        var i = tips.len;
        while (i != 0) {
            i -= 1;
            if (std.mem.eql(u8, actions[i].branch.name, target.name)) return tips[i];
        }
        return target.oid;
    }

    fn requireNewBranch(self: *Cli, name: []const u8) !void {
        if (!Plan.validName(name)) return error.InvalidBranch;
        _ = try self.command(&.{ "check-ref-format", "--branch", name }, 1024, false);
        const ref = try self.branchRef(name);
        const found = try self.command(&.{ "for-each-ref", "--ignore-case", "--format=%(refname)", ref }, 32768, false);
        if (found.len != 0) return error.ExistingBranch;
        // A branch named "topic" also blocks "topic/sub".
        var index = "refs/heads/".len;
        while (std.mem.findScalarPos(u8, ref, index, '/')) |sep| {
            const prefix = ref[0..sep];
            const matches = try self.command(&.{ "for-each-ref", "--ignore-case", "--format=%(refname)", prefix }, 1024 * 1024, false);
            var lines = std.mem.tokenizeAny(u8, matches, "\r\n");
            while (lines.next()) |line| if (std.ascii.eqlIgnoreCase(prefix, line)) return error.ExistingBranch;
            index = sep + 1;
        }
    }

    fn validateSources(self: *Cli, plan: Plan, actions: []const Plan, tips: []const []const u8) !void {
        for (0..plan.sourceCount()) |i| {
            if (Plan.local(plan.source(i)) catch null) |other|
                try self.requireRef(try self.branchRef(other.name), expected(other, actions, tips));
        }
    }

    fn applyPlan(self: *Cli, status: *const model.Status, actions: []const Plan, completed: *std.atomic.Value(usize)) !void {
        if (status.files.len != 0) return error.DirtyWorkTree;
        if (!std.mem.eql(u8, status.root, try self.workTree()) or
            !std.mem.eql(u8, status.records, try self.statusBytes())) return error.StaleGitIndex;
        try self.requireClean();
        // Preflight every action before the first write.
        for (actions) |plan| {
            if (plan.kind == .branch) {
                try self.requireNewBranch(plan.branch.name);
            } else if (!plan.pending_branch) {
                try self.requireRef(try self.branchRef(plan.branch.name), plan.branch.oid);
            }
            try self.validateSources(plan, actions, &.{});
            if (plan.kind == .rebase) {
                const backup = try plan.backupName(self.a);
                self.requireNewBranch(backup) catch |err| {
                    if (err == error.ExistingBranch) return error.GitBackupExists;
                    return err;
                };
            }
        }

        var tips: [Plan.Queue.capacity][]const u8 = undefined;
        var checkout: ?usize = null;
        for (actions, 0..) |plan, i| {
            const ref = try self.branchRef(plan.branch.name);
            const before = expected(plan.branch, actions, tips[0..i]);
            if (checkout) |j| {
                try self.requireCheckout(try self.branchRef(actions[j].branch.name), tips[j]);
            } else if (!std.mem.eql(u8, status.records, try self.statusBytes())) return error.StaleGitIndex;
            try self.requireClean();
            if (plan.kind != .branch) try self.requireRef(ref, before);
            try self.validateSources(plan, actions, tips[0..i]);
            for (Plan.steps) |step| {
                const args = try plan.arguments(self.a, step) orelse continue;
                if (step == .apply and plan.kind != .branch) {
                    try self.requireCheckout(ref, before);
                    if (plan.switch_branch) try self.requireClean();
                }
                _ = try self.command(args, 2 * 1024 * 1024, false);
            }
            if (plan.kind == .branch) {
                try self.requireRef(ref, plan.branch.oid);
                tips[i] = plan.branch.oid;
            } else {
                tips[i] = std.mem.trimEnd(u8, try self.command(&.{ "rev-parse", "--verify", "HEAD" }, 1024, false), "\r\n");
                if (!model.validOid(tips[i])) return error.InvalidGitLog;
                checkout = i;
            }
            completed.store(i + 1, .release);
        }
    }

    fn mergeOperation(self: *Cli) !Merge.Operation {
        const directory = std.mem.trimEnd(u8, try self.command(&.{ "rev-parse", "--absolute-git-dir" }, 32768, false), "\r\n");
        if (!path.isAbsolute(directory)) return error.InvalidGitPath;
        for ([_][]const u8{ "rebase-merge", "rebase-apply", "CHERRY_PICK_HEAD", "REVERT_HEAD", "MERGE_HEAD" }, [_]Merge.Operation{ .rebase, .rebase, .pick, .revert, .merge }) |marker, op| {
            _ = Io.Dir.cwd().statFile(self.io, try path.join(self.a, &.{ directory, marker }), .{}) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            return op;
        }
        return .other;
    }

    fn conflictFile(self: *Cli, repo: *const model.Status, index: usize) !model.File {
        if (index >= repo.files.len) return error.GitNotReady;
        const file = repo.files[index];
        if (file.unmerged == null or file.directory or file.submodule or !model.validName(file.path)) return error.MergeUnsupported;
        if (!std.mem.eql(u8, repo.root, try self.workTree())) return error.StaleGitIndex;
        const fresh = try model.parseStatus(self.a, self.cwd, try self.statusBytes());
        const now = fresh.files[fresh.find(file.path, .conflicted) orelse return error.StaleGitIndex];
        // Other edited files are independent. Check HEAD and *this* set of
        // three stages, so a save elsewhere won't discard a merge draft.
        if (!std.mem.eql(u8, fresh.head, repo.head) or !std.mem.eql(u8, fresh.branch, repo.branch) or
            !std.mem.eql(u8, file.unmerged.?, now.unmerged.?)) return error.StaleGitIndex;
        return file;
    }

    fn readRegular(self: *Cli, file: model.File) ![]const u8 {
        const dir = Io.Dir.cwd();
        // Don't replace a symlink or follow a redirected parent directory.
        var pieces = std.mem.splitScalar(u8, file.path, '/');
        var current = self.cwd;
        while (pieces.next()) |piece| {
            current = try path.join(self.a, &.{ current, piece });
            const stat = try dir.statFile(self.io, current, .{ .follow_symlinks = false });
            if (pieces.peek() == null) {
                if (stat.kind != .file) return error.MergeUnsupported;
                if (stat.size > Merge.limit) return error.MergeTooLarge;
            } else if (stat.kind != .directory) return error.MergeUnsupported;
        }
        return dir.readFileAlloc(self.io, file.absolute, self.a, .limited(Merge.limit));
    }

    fn readConflict(self: *Cli, repo: *const model.Status, index: usize) !Merge.Inputs {
        const file = try self.conflictFile(repo, index);
        var fields = std.mem.tokenizeScalar(u8, file.unmerged.?, ' ');
        for (0..3) |_| _ = fields.next() orelse return error.InvalidGitStatus;
        var modes: [4][]const u8 = undefined;
        for (&modes) |*m| m.* = fields.next() orelse return error.InvalidGitStatus;
        var ids: [3][]const u8 = undefined;
        for (&ids) |*id| {
            id.* = fields.next() orelse return error.InvalidGitStatus;
            if (!model.validOid(id.*)) return error.InvalidGitStatus;
        }
        // A deletion, symlink, submodule or mode conflict needs an explicit
        // Git operation, never turn it into an empty regular file.
        for (modes, 0..) |mode, i| {
            if (i == 0 and std.mem.eql(u8, mode, "000000")) continue;
            if (!std.mem.eql(u8, mode, "100644") and !std.mem.eql(u8, mode, "100755")) return error.MergeUnsupported;
        }
        if (!std.mem.eql(u8, modes[1], modes[2])) return error.MergeUnsupported;
        const working = try self.readRegular(file);
        try merge_model.validate(working);
        var blobs: [3]?[]const u8 = @splat(null);
        for (ids, 0..) |id, i| {
            if (i == 0 and std.mem.eql(u8, modes[0], "000000")) continue;
            const blob = try self.command(&.{ "cat-file", "blob", id }, Merge.limit, false);
            try merge_model.validate(blob);
            blobs[i] = blob;
        }
        // --stdout is essential here: no object or worktree file is written.
        // Older Git versions may lack --object-id. The real markers in the
        // working file remain authoritative in either case.
        const diff3 = if (blobs[0] != null) self.command(&.{
            "merge-file", "--object-id", "--diff3", "-p", "-L", "ours", "-L", "base", "-L", "theirs", ids[1], ids[0], ids[2],
        }, Merge.limit, false) catch |err| switch (err) {
            error.GitCommandFailed, error.StreamTooLong => null,
            else => return err,
        } else null;
        self.diagnostic.* = "";
        return .{
            .path = try self.a.dupe(u8, file.absolute),
            .operation = try self.mergeOperation(),
            .working = working,
            .ours = blobs[1].?,
            .theirs = blobs[2].?,
            .base = blobs[0],
            .diff3 = diff3,
        };
    }

    fn resolveConflict(self: *Cli, repo: *const model.Status, index: usize, previous: []const u8, result: []const u8) ![]const u8 {
        try merge_model.validate(result);
        if (merge_model.hasMarkers(result)) return error.UnresolvedConflict;
        const file = try self.conflictFile(repo, index);
        if (!std.mem.eql(u8, previous, try self.readRegular(file))) return error.MergeFileChanged;
        if (!std.mem.eql(u8, previous, result)) {
            var temp = try Io.Dir.cwd().createFileAtomic(self.io, file.absolute, .{ .replace = true });
            defer temp.deinit(self.io);
            try temp.file.writeStreamingAll(self.io, result);
            try temp.file.sync(self.io);
            _ = try self.conflictFile(repo, index);
            if (!std.mem.eql(u8, previous, try self.readRegular(file))) return error.MergeFileChanged;
            try temp.replace(self.io);
        }
        if (!std.mem.eql(u8, result, try self.readRegular(file))) return error.MergeFileChanged;
        _ = self.command(&.{ "add", "--", file.path }, 128 * 1024, false) catch return error.MergeStageFailed;
        return self.a.dupe(u8, file.absolute);
    }

    fn mutate(self: *Cli, status: *const model.Status, req: Request) !void {
        const limit = 128 * 1024;
        // Opening the panel grants no write access. Revalidate a pending user
        // action if Git's working tree, HEAD, staged object IDs, or paths changed.
        if (!std.mem.eql(u8, status.root, try self.workTree()) or
            !std.mem.eql(u8, status.records, try self.statusBytes())) return error.StaleGitIndex;
        if (req.op == .commit) {
            const message = std.mem.trim(u8, req.message, " \t\r\n");
            if (message.len == 0 or status.count(.staged) == 0 or status.count(.conflicted) != 0) return error.GitNotReady;
            // A local commit uses Git's regular hooks and signing policy.
            // No shell expansion, implicit "add -A", amend or network action.
            _ = try self.command(&.{ "commit", "--quiet", "-m", message }, limit, false);
            return;
        }
        if (req.index >= status.files.len) return error.GitNotReady;
        const file = status.files[req.index];
        if (!model.validName(file.path) or file.directory) return error.InvalidGitPath;
        switch (req.op) {
            .stage => {
                if (file.group == .staged) return error.GitNotReady;
                _ = try self.command(&.{ "add", "--", file.path }, limit, false);
            },
            .unstage => {
                if (file.group != .staged) return error.GitNotReady;
                if (status.head.len == 0) {
                    // With an unborn branch there is no HEAD tree to restore.
                    // --cached leaves the user's working copy untouched.
                    _ = try self.command(&.{ "rm", "--cached", "--", file.path }, limit, false);
                } else if (file.original != null and file.code == 'R') {
                    const old = file.original.?;
                    if (!model.validName(old)) return error.InvalidGitPath;
                    _ = try self.command(&.{ "restore", "--staged", "--", old, file.path }, limit, false);
                } else _ = try self.command(&.{ "restore", "--staged", "--", file.path }, limit, false);
            },
            else => return error.GitNotReady,
        }
    }
};
