//! Native Git smoke test. Only a freshly created worktree inside the build
//! cache is allowed to receive stage, unstage or commit events.
const std = @import("std");
const App = @import("../workbench/app.zig");
const ui = @import("../workbench/interface.zig");
const Panel = @import("zide_ui").GitPanel;
const events = @import("input.zig");
const capture = @import("frame_capture.zig");
const api = @import("win").api;
const scenario = @import("scenario.zig").spec(.git);
const base = scenario.base;
const branch = "feature/meter";
const base_commits = 6;
const subject = "改进电平表 · peak hold";
const source = "meter.zig";
const notes = "设计 草稿.md";
const before =
    \\const std = @import("std");
    \\
    \\pub const Meter = struct {
    \\    peak: f32 = 0,
    \\
    \\    pub fn push(self: *Meter, input: f32) void {
    \\        self.peak = @max(self.peak, input);
    \\    }
    \\
    \\    pub fn level(self: Meter) f32 {
    \\        return self.peak;
    \\    }
    \\};
    \\
;
const after =
    \\const std = @import("std");
    \\
    \\pub const Meter = struct {
    \\    peak: f32 = 0,
    \\    hold: u16 = 0,
    \\    clipped: bool = false,
    \\
    \\    pub fn push(self: *Meter, input: f32) void {
    \\        const sample = @abs(input);
    \\        if (sample >= 1) self.clipped = true;
    \\        if (sample >= self.peak) {
    \\            self.peak = sample;
    \\            self.hold = 480;
    \\        } else if (self.hold > 0) {
    \\            self.hold -= 1;
    \\        } else {
    \\            self.peak *= 0.985;
    \\        }
    \\    }
    \\
    \\    pub fn level(self: Meter) f32 {
    \\        return std.math.clamp(self.peak, 0, 1);
    \\    }
    \\
    \\    pub fn decibels(self: Meter) f32 {
    \\        return 20.0 * @log10(@max(self.peak, 1e-5));
    \\    }
    \\
    \\    pub fn reset(self: *Meter) void {
    \\        self.* = .{};
    \\    }
    \\};
    \\
    \\test "negative transient" {
    \\    var meter: Meter = .{};
    \\    meter.push(-0.75);
    \\    meter.push(0.0);
    \\    try std.testing.expectEqual(0.75, meter.level());
    \\}
    \\
;
var root: []const u8 = undefined;
var initial_path: []const u8 = undefined;
var stage: usize = 0;
var next: f32 = 0;
var started: f32 = 0;
var settled = false;

fn git(proc: std.process.Init, env: *const std.process.Environ.Map, exe: []const u8, args: []const []const u8) !void {
    try gitExit(proc, env, exe, args, 0);
}
fn gitExit(proc: std.process.Init, env: *const std.process.Environ.Map, exe: []const u8, args: []const []const u8, expected: u8) !void {
    const a = proc.arena.allocator();
    const result = try std.process.run(a, proc.io, .{
        .argv = try std.mem.concat(a, []const u8, &.{ &.{exe}, args }),
        .cwd = .{ .path = root },
        .environ_map = env,
        .create_no_window = true,
        .timeout = .{ .duration = .{ .raw = .fromSeconds(15), .clock = .awake } },
    });
    if (result.term != .exited or result.term.exited != expected) {
        std.debug.print("Git fixture failed: {s}\n", .{result.stderr});
        return error.GitFixtureFailed;
    }
}

pub fn prepare(proc: std.process.Init) !void {
    const a = proc.arena.allocator();
    if (!std.mem.eql(u8, proc.environ_map.get("ZIDE_STATE") orelse "", scenario.state)) return error.BadTestState;
    const args = try proc.minimal.args.toSlice(a);
    if (args.len != 2 or !std.mem.eql(u8, args[1], base)) return error.BadGitFixturePath;
    const cwd = std.Io.Dir.cwd();
    const io = proc.io;
    try cwd.createDirPath(io, base);
    var id: [8]u8 = undefined;
    io.random(&id);
    const name = try std.fmt.allocPrint(a, base ++ "/Audio Studio {x}", .{&id});
    try cwd.createDir(io, name, .default_dir);
    root = try cwd.realPathFileAlloc(io, name, a);
    initial_path = try std.fs.path.join(a, &.{ root, "README.md" });
    var dir = try cwd.openDir(io, name, .{});
    defer dir.close(io);

    // Start the fixture without inheriting repository redirects or hooks.
    // The panel receives the same temporary identity via this process's map.
    var env = std.process.Environ.Map.init(a);
    for ([_][]const u8{ "PATH", "PATHEXT", "SystemRoot", "SystemDrive", "WINDIR", "ComSpec", "ZIDE_GIT_EXE" }) |k| {
        if (proc.environ_map.get(k)) |value| try env.put(k, value);
    }
    const parent = std.fs.path.dirname(root).?;
    for ([_][]const u8{ "USERPROFILE", "HOME", "XDG_CONFIG_HOME", "TEMP", "TMP" }) |k| try env.put(k, parent);
    const settings = [_][2][]const u8{
        .{ "GIT_CONFIG_NOSYSTEM", "1" },
        .{ "GIT_CONFIG_GLOBAL", try std.fs.path.join(a, &.{ root, ".git", "fixture-config" }) },
        .{ "GIT_CEILING_DIRECTORIES", parent },
        .{ "GIT_TERMINAL_PROMPT", "0" },
        .{ "GIT_AUTHOR_NAME", "Zide Studio" },
        .{ "GIT_COMMITTER_NAME", "Zide Studio" },
        .{ "GIT_AUTHOR_EMAIL", "studio@example.invalid" },
        .{ "GIT_COMMITTER_EMAIL", "studio@example.invalid" },
    };
    for (settings) |item| {
        try env.put(item[0], item[1]);
        try proc.environ_map.put(item[0], item[1]);
    }
    const exe = try Panel.Local.executable(a, io, &env);
    try git(proc, &env, exe, &.{ "init", "-q", "--initial-branch=main", "--template=", "." });
    try dir.writeFile(io, .{ .sub_path = ".gitignore", .data = ".zide/\n.zig-cache/\nzig-out/\n" });
    try dir.writeFile(io, .{ .sub_path = source, .data = before });
    const text = "# Audio Studio\n\nPeak meter and gain controls.\n";
    try dir.writeFile(io, .{ .sub_path = "README.md", .data = text });
    try git(proc, &env, exe, &.{ "add", "--", ".gitignore", source, "README.md" });
    try git(proc, &env, exe, &.{ "commit", "-q", "-m", "Add an audio meter" });
    try git(proc, &env, exe, &.{ "tag", "-a", "v0.1", "-m", "First preview" });
    try git(proc, &env, exe, &.{ "checkout", "-q", "-b", "audio/gain" });
    try dir.writeFile(io, .{ .sub_path = "gain.zig", .data = "pub const unity: f32 = 1.0;\n" });
    try git(proc, &env, exe, &.{ "add", "--", "gain.zig" });
    try git(proc, &env, exe, &.{ "commit", "-q", "-m", "Add a unity gain stage" });
    try dir.writeFile(io, .{ .sub_path = "gain.zig", .data = "pub const unity: f32 = 1.0;\npub const smoothing = 0.02;\n" });
    try git(proc, &env, exe, &.{ "commit", "-aq", "-m", "Smooth the gain envelope" });
    try git(proc, &env, exe, &.{ "checkout", "-q", "main" });
    try git(proc, &env, exe, &.{ "commit", "-q", "--allow-empty", "-m", "Prepare stereo routing" });
    try git(proc, &env, exe, &.{ "merge", "-q", "--no-ff", "-m", "Merge gain controls into the mixer", "audio/gain" });
    try git(proc, &env, exe, &.{ "update-ref", "refs/remotes/origin/main", "HEAD" });
    try git(proc, &env, exe, &.{ "checkout", "-q", "-b", "lab/spectrum", "main~1" });
    try git(proc, &env, exe, &.{ "commit", "-q", "--allow-empty", "-m", "试验频谱分析窗口" });
    try git(proc, &env, exe, &.{ "commit", "-q", "--allow-empty", "-m", "Tune spectral falloff" });
    for ([_][]const u8{ "fx/delay", "audio/live" }, [_][]const u8{ "delay.zig", "live.zig" }) |line, file| {
        try git(proc, &env, exe, &.{ "checkout", "-q", "-b", line, "main" });
        try dir.writeFile(io, .{ .sub_path = file, .data = "pub const enabled = true;\n" });
        try git(proc, &env, exe, &.{ "add", "--", file });
        try git(proc, &env, exe, &.{ "commit", "-q", "-m", if (file[0] == 'd') "Add stereo delay" else "Monitor live input" });
    }
    try git(proc, &env, exe, &.{ "checkout", "-q", "-b", branch, "main" });
    try git(proc, &env, exe, &.{ "commit", "-q", "--allow-empty", "-m", "Separate peak and RMS readings" });
    try dir.writeFile(io, .{ .sub_path = source, .data = after });
    try git(proc, &env, exe, &.{ "add", "--", source });
    try dir.writeFile(io, .{ .sub_path = "README.md", .data = text ++ "\n## Peak hold\n\nKeep the highest level for 480 samples.\n" });
    try dir.writeFile(io, .{ .sub_path = notes, .data = "# 电平表\n\n保留峰值并平滑回落。\n" });
}

fn expectNotice(app: *App, zh: []const u8, en: []const u8) !void {
    const prefix = if (ui.i18n.language() == .zh) zh else en;
    const history = &app.overlay.notifications;
    for (0..history.count) |age| {
        const note = history.at(age);
        if (note.failed or !std.mem.startsWith(u8, note.text(), prefix)) continue;
        for (app.desk.main.list.commands.items) |cmd| {
            if (cmd.paint == .text and std.mem.startsWith(u8, cmd.paint.text.value, prefix)) return error.InlineGitNotice;
        }
        return;
    }
    return error.MissingGitNotice;
}

fn shot(app: *App, name: []const u8) !void {
    try capture.save(app.process.io, app.allocator, app.desk.main.renderer, name);
}
fn click(s: *App.Surface, action: Panel.Action) !void {
    try events.click(s, try events.target(s, .{ .git = action }));
}
fn fileIndex(repo: *const Panel.Status, group: Panel.Group) !usize {
    return repo.find(source, group) orelse error.MissingMeterFile;
}
fn validated(app: *App) !*const Panel.Status {
    const layer = app.layer;
    if (!layer.frame.dock.isActive(.git)) return error.MissingGitPanel;
    if (layer.git.errorMessage() != null) return error.GitPanelFailure;
    const repo = layer.git.status() orelse return error.MissingGitStatus;
    if (!layer.ws.folders.equal(layer.workingDirectory(), root) or !layer.ws.folders.equal(repo.root, root) or !std.mem.eql(u8, repo.branch, branch))
        return error.WrongGitRepository;
    return repo;
}
fn center(b: ui.Rect) ui.Point {
    return .{ .x = ui.cx(b), .y = ui.cy(b) };
}
fn annotationCount(s: *App.Surface, label: []const u8) usize {
    var count: usize = 0;
    for (s.list.commands.items) |command| {
        if (command.paint == .text and std.mem.eql(u8, command.paint.text.value, label)) count += 1;
    }
    return count;
}
fn graphTip(panel: *Panel, name: []const u8) !usize {
    const graph = panel.graph() orelse return error.MissingGraph;
    for (graph.nodes, 0..) |node, i| for (node.refs) |ref| {
        if (std.mem.eql(u8, ref.name, name)) return i;
    };
    return error.NoBranchTip;
}
fn gesture(s: *App.Surface, panel: *Panel, rebase: bool) !void {
    const head = try graphTip(panel, branch);
    const other = try graphTip(panel, "lab/spectrum");
    const from = try events.target(s, .{ .git = if (rebase) .{ .graph_card = head } else .{ .graph_pin = other } });
    const to = try events.target(s, .{ .git = .{ .graph_card = if (rebase) other else head } });
    try events.drag(s, from, to, rebase);
}
fn link(s: *App.Surface, from: Panel.Action, to: Panel.Action) !void {
    try events.drag(s, try events.target(s, .{ .git = from }), try events.target(s, .{ .git = to }), false);
}

/// Simulate a terminal doing a merge while the panel is hidden. Only the
/// randomly named repository created in prepare() can reach these commands.
fn conflicts(proc: std.process.Init) !void {
    const a = proc.arena.allocator();
    var env = try proc.environ_map.clone(a);
    defer env.deinit();
    try Panel.Local.configure(&env);
    const exe = try Panel.Local.executable(a, proc.io, &env);
    const cwd = std.Io.Dir.cwd();
    var folder = try cwd.openDir(proc.io, root, .{});
    defer folder.close(proc.io);
    const original = try folder.readFileAlloc(proc.io, source, a, .limited(32768));
    if (!std.mem.eql(u8, original, after)) return error.UnexpectedMergeInput;
    try git(proc, &env, exe, &.{ "switch", "-q", "-c", "audio/broadcast" });
    for ([_]bool{ true, false }) |incoming| {
        if (!incoming) try git(proc, &env, exe, &.{ "switch", "-q", "mix/release" });
        const meter = try std.mem.replaceOwned(u8, a, after, "self.hold = 480;", if (incoming) "self.hold = 960;" else "self.hold = 640;");
        const result = try std.mem.replaceOwned(u8, a, meter, "1e-5", if (incoming) "1e-7" else "1e-6");
        try folder.writeFile(proc.io, .{ .sub_path = source, .data = result });
        try folder.writeFile(proc.io, .{ .sub_path = "README.md", .data = if (incoming) "# Broadcast meters\n" else "# Release meters\n" });
        try git(proc, &env, exe, &.{ "commit", "-aq", "-m", if (incoming) "Hold peaks for broadcast" else "Set release defaults" });
    }
    try gitExit(proc, &env, exe, &.{ "merge", "--no-edit", "audio/broadcast" }, 1);
}

fn extendTestHistory(app: *App) !void {
    const proc = app.process;
    const a = proc.arena.allocator();
    if (!app.layer.ws.folders.equal(app.layer.workingDirectory(), root)) return error.WrongGitRepository;
    var env = try proc.environ_map.clone(a);
    defer env.deinit();
    try Panel.Local.configure(&env);
    const exe = try Panel.Local.executable(a, proc.io, &env);
    // Finish the isolated fixture's merge explicitly, then add a page of
    // commits without changing any file or performing a network operation.
    try git(proc, &env, exe, &.{ "commit", "-q", "-m", "Resolve the fixture's two conflicts" });
    for (1..25) |i| {
        const msg = try std.fmt.allocPrint(a, "Meter calibration {d}", .{i});
        try git(proc, &env, exe, &.{ "commit", "--allow-empty", "-q", "-m", msg });
    }
}

fn checkMergeDisk(app: *App) !void {
    const a = app.allocator;
    var folder = try std.Io.Dir.cwd().openDir(app.process.io, root, .{});
    defer folder.close(app.process.io);
    const bytes = try folder.readFileAlloc(app.process.io, source, a, .limited(32768));
    defer a.free(bytes);
    if (std.mem.find(u8, bytes, "self.hold = 720;") == null or std.mem.find(u8, bytes, "1e-7") == null or
        std.mem.find(u8, bytes, "<<<<<<<") != null) return error.BadMergedContent;
    if (app.layer.ws.doc().dirty() or !std.mem.eql(u8, app.layer.ws.doc().text(), bytes)) return error.MergedTabNotUpdated;
}

pub fn exercise(app: *App) !void {
    const now = app.time();
    if (now < next) return;
    next = now + 0.03;
    const s = &app.desk.main;
    const layer = app.layer;
    const panel = &layer.git;
    errdefer std.debug.print("Git window stage {d}, cwd {s}, loading {}, issue {s}, notice {s}\n", .{ stage, layer.workingDirectory(), panel.loading(), panel.errorMessage() orelse "-", app.overlay.notifications.latest() orelse "-" });
    if (stage > 0 and now - started > 30) return error.GitWindowTimeout;
    if (stage >= 2) {
        if (panel.loading()) {
            settled = false;
            return;
        }
        // The worker can complete in the same tick as this probe. Wait for
        // a paint before using the newly selected file's controls.
        if (!settled) {
            settled = true;
            next = now + 0.1;
            app.desk.invalidate();
            return;
        }
    }
    const repo = if (stage >= 2 and stage <= 44) try validated(app) else undefined;
    const doc = layer.ws.doc();
    switch (stage) {
        0 => {
            app.sound.enabled = false;
            app.setLanguage(.zh);
            app.setRenderStyle(.matte);
            app.theme = .dark;
            try app.openLayer(initial_path);
        },
        1 => {
            if (app.deck.pending != null or !layer.ws.folders.equal(layer.workingDirectory(), root)) return;
            try events.key(s, 'G', .{ .control = true, .shift = true });
        },
        2 => {
            if (repo.files.len != 3 or repo.count(.staged) != 1 or repo.count(.modified) != 1 or repo.find(notes, .untracked) == null or repo.history.len != base_commits)
                return error.GitStatusMismatch;
            try click(s, .{ .select = try fileIndex(repo, .staged) });
        },
        3 => {
            const patch = panel.preview() orelse return error.MissingFilePatch;
            if (patch.added < 20 or patch.removed < 2 or panel.diff_bounds.empty()) return error.WrongFilePatch;
            try shot(app, "git-changes");
            try events.wheel(s, center(panel.diff_bounds), -120);
            if (panel.diff_first == 0) return error.GitWheelNotRouted;
        },
        4 => {
            if (panel.compact) try click(s, .back);
        },
        5 => try click(s, .{ .unstage = try fileIndex(repo, .staged) }),
        6 => {
            if (repo.count(.staged) != 0 or repo.count(.modified) != 2) return error.GitUnstageFailed;
            try click(s, .{ .stage = try fileIndex(repo, .modified) });
        },
        7 => {
            if (repo.count(.staged) != 1 or repo.count(.modified) != 1) return error.GitStageFailed;
            try click(s, .message);
            if (!panel.hasFocus()) return error.GitInputUnfocused;
            try events.typeText(s, subject);
            if (!panel.canCommit() or !std.mem.eql(u8, panel.field.value(), subject)) return error.BadCommitMessage;
        },
        8 => try click(s, .commit),
        9 => {
            if (!panel.confirming or repo.history.len != base_commits) return error.MissingCommitConfirmation;
            try shot(app, "git-confirm");
            try click(s, .cancel_commit);
        },
        10 => {
            if (panel.confirming or repo.history.len != base_commits or !panel.canCommit()) return error.GitConfirmationNotCancelled;
            try click(s, .message);
            try events.key(s, api.VK_RETURN, events.ctrl);
            if (!panel.confirming) return error.CommitShortcutNotRouted;
        },
        11 => try click(s, .confirm_commit),
        12 => {
            try expectNotice(app, "已提交", "Committed");
            if (repo.history.len != base_commits + 1 or !std.mem.eql(u8, repo.history[0].subject, subject) or repo.count(.staged) != 0 or
                repo.find(notes, .untracked) == null or repo.count(.modified) != 1 or panel.field.value().len != 0)
                return error.GitCommitMismatch;
            app.setLanguage(.en);
            try app.command(.theme_light);
            try click(s, .history);
        },
        13 => try click(s, .{ .choose_commit = 0 }),
        14 => {
            const patch = panel.preview() orelse return error.MissingCommitPatch;
            if (panel.tab != .history or panel.chosen != 0 or patch.added < 20 or patch.removed < 2 or panel.diff_bounds.empty())
                return error.WrongCommitPatch;
            try shot(app, "git-history-light");
            try click(s, .graph);
        },
        15 => {
            const g = panel.graph() orelse return error.MissingGraph;
            if (g.nodes.len != base_commits + 5 or g.lanes < 2 or g.head == null or panel.current_node != g.head) return error.WrongGraph;
            try shot(app, "git-graph-light");
            try events.wheel(s, center(panel.list_bounds), -120);
            if (panel.list_first == 0) return error.GraphWheelNotRouted;
        },
        16 => try click(s, .graph_head),
        17 => {
            if (!std.mem.eql(u8, panel.graphCommit().?.oid, repo.head)) return error.GraphHead;
            _ = try events.target(s, .{ .git = .{ .choose_node = panel.current_node.? } });
            try click(s, .graph_scope);
        },
        18 => {
            const g = panel.graph() orelse return error.MissingGraph;
            if (g.scope != .current or g.nodes.len != repo.history.len) return error.WrongScope;
            try click(s, .graph_scope);
            app.setLanguage(.zh);
            try app.command(.theme_dark);
        },
        19 => {
            try events.click(s, try events.target(s, .{ .dock = .{ .zoom = layer.frame.dock.find(.git).? } }));
        },
        20 => {
            const g = panel.graph() orelse return error.MissingGraph;
            if (g.scope != .all or g.nodes.len != base_commits + 5) return error.WrongScope;
            try shot(app, "git-graph");
            for (g.nodes, 0..) |*node, i| {
                if (node.merge()) {
                    try click(s, .{ .choose_node = i });
                    break;
                }
            } else return error.MissingMerge;
        },
        21 => {
            const patch = panel.preview() orelse return error.MissingMergePatch;
            if (patch.added != 2 or panel.diff_bounds.empty()) return error.WrongMergePatch;
            try shot(app, "git-graph-diff");
            try click(s, .back);
        },
        22 => {
            if (panel.show_detail) return error.DiffNotDismissed;
            try events.click(s, try events.target(s, .{ .dock = .{ .zoom = layer.frame.dock.find(.git).? } }));
        },
        23 => {
            try click(s, .changes);
        },
        24 => try click(s, .refresh),
        25 => {
            if (panel.tab != .changes or repo.history.len != base_commits + 1 or repo.files.len != 2) return error.GitRefreshFailed;
            try click(s, .{ .select = repo.find(notes, .untracked) orelse return error.MissingNotes });
        },
        26 => {
            const patch = panel.preview() orelse return error.MissingUntrackedPreview;
            if (patch.added != 3 or patch.removed != 0) return error.BadUntrackedPreview;
            if (panel.compact) try click(s, .back);
        },
        27 => {
            const file = repo.find(notes, .untracked) orelse return error.MissingNotes;
            if (panel.list_bounds.width > 218) {
                try click(s, .{ .open = file });
            } else {
                const p = try events.target(s, .{ .git = .{ .select = file } });
                try events.click(s, p);
                try events.click(s, p);
            }
        },
        28 => {
            if (!std.mem.eql(u8, std.fs.path.basename(layer.ws.doc().path), notes)) return error.GitOpenFailed;
            try click(s, .{ .stage = repo.find("README.md", .modified) orelse return error.MissingReadme });
        },
        29 => try click(s, .{ .stage = repo.find(notes, .untracked) orelse return error.MissingNotes }),
        30 => {
            try click(s, .message);
            try events.typeText(s, "Document the peak hold settings");
            try events.key(s, api.VK_RETURN, events.ctrl);
        },
        31 => try click(s, .confirm_commit),
        32 => {
            if (repo.files.len != 0) return error.WorkTreeNotClean;
            try click(s, .graph);
        },
        33 => try events.click(s, try events.target(s, .{ .dock = .{ .zoom = layer.frame.dock.find(.git).? } })),
        34 => try click(s, .graph_canvas),
        35 => {
            if (!panel.canvas.enabled) return error.NoGraphCanvas;
            try shot(app, "git-canvas");
            const p = try events.target(s, .{ .git = .{ .graph_card = try graphTip(panel, "lab/spectrum") } });
            try events.drag(s, p, .{ .x = p.x - 64, .y = p.y + 25 }, false);
        },
        36 => {
            if (panel.canvas.moves.count() != 1 or panel.canvas.plan.current() != null) return error.NodeNotMoved;
            const scale = panel.canvas.scale;
            try events.wheel(s, center(panel.canvas.bounds), 120);
            if (panel.canvas.scale <= scale) return error.BadGraphZoom;
        },
        37 => try click(s, .graph_fit),
        38 => try gesture(s, panel, false),
        39 => {
            if ((panel.canvas.plan.current() orelse return error.NoMergePreview).kind != .merge) return error.WrongGesture;
            try shot(app, "git-canvas-merge");
            try events.key(s, api.VK_ESCAPE, .{});
        },
        40 => {
            if (panel.canvas.plan.current() != null) return error.FailedCancel;
            try gesture(s, panel, true);
        },
        41 => {
            if ((panel.canvas.plan.current() orelse return error.NoRebasePreview).kind != .rebase) return error.WrongGesture;
            try shot(app, "git-canvas-rebase");
            try click(s, .clear_plan);
        },
        42 => try gesture(s, panel, false),
        43 => {
            const edit = panel.canvas.plan.current() orelse return error.NoMergePreview;
            if (edit.kind != .merge or edit.to != panel.graph().?.head or repo.history.len != base_commits + 2) return error.PreviewModifiedGit;
            try click(s, .{ .run_plan = panel.canvas.plan.version });
        },
        44 => {
            const g = panel.graph() orelse return error.MissingGraph;
            if (!g.nodes[g.head.?].merge() or !panel.canvas.notice or repo.history.len != base_commits + 5) return error.GraphMergeFailed;
            try expectNotice(app, "计划执行完成", "Plan completed");
            try shot(app, "git-canvas-done");
            try events.click(s, try events.target(s, .{ .dock = .{ .zoom = layer.frame.dock.find(.git).? } }));
            if (!app.editor_options.line_blame) try app.act(.{ .editor_option = .line_blame });
            doc.move(0, false);
        },
        45 => {
            const line = layer.blame.get(doc, 0) orelse return;
            if (!std.mem.eql(u8, line.author, "Zide Studio") or line.uncommitted()) return error.BadNotesBlame;
            const file = try std.fs.path.join(app.allocator, &.{ root, source });
            defer app.allocator.free(file);
            try app.openFile(file);
            if (layer.blame.get(layer.ws.doc(), 0) != null) return error.StaleDocumentBlame;
            layer.ws.doc().move(layer.ws.doc().at(4, 12), false);
        },
        46 => {
            const line = layer.blame.get(doc, 4) orelse return;
            const history = panel.status().?.history;
            const hash = for (history) |item| {
                if (std.mem.eql(u8, item.subject, subject)) break item.short();
            } else return error.MissingMeterCommit;
            if (!std.mem.eql(u8, line.hash, hash)) return error.WrongLineCommit;
            var buf: [96]u8 = undefined;
            const label = try std.fmt.bufPrint(&buf, "Zide Studio  ·  {s}", .{hash});
            if (annotationCount(s, label) == 0) return;
            if (annotationCount(s, label) != 1) return error.ExtraLineBlame;
            try shot(app, "git-current-line");
            doc.move(doc.startOf(4), false);
            try doc.insert("    // still local\n");
            doc.move(doc.startOf(4) + 8, false);
            if (layer.blame.get(doc, 4) != null) return error.StaleEditBlame;
        },
        47 => {
            const line = layer.blame.get(doc, 4) orelse return;
            if (!line.uncommitted()) return error.NewLineMisattributed;
            if (annotationCount(s, "未提交") == 0) return;
            try shot(app, "git-uncommitted");
            doc.move(doc.startOf(5), false);
            const moved = layer.blame.get(doc, 5) orelse return error.NearbyBlameMiss;
            if (moved.uncommitted() or !std.mem.eql(u8, moved.author, "Zide Studio")) return error.ShiftedLineMisattributed;
            try doc.undo(false);
            try app.act(.{ .editor_option = .line_blame });
        },
        48 => {
            if (doc.dirty() or app.editor_options.line_blame or layer.blame.query != null or annotationCount(s, "未提交") != 0)
                return error.BlameNotDisabled;
            try events.click(s, try events.target(s, .{ .dock = .{ .zoom = layer.frame.dock.find(.git).? } }));
        },
        49 => try click(s, .graph_head),
        50 => {
            try click(s, .graph_fit);
            try click(s, .{ .new_node = .branch });
        },
        51 => {
            if (!panel.hasFocus() or panel.branch_base != panel.graph().?.head) return error.MissingBranchField;
            try events.typeText(s, "mix/release");
        },
        52 => {
            try shot(app, "git-new-branch");
            try events.key(s, api.VK_RETURN, .{});
        },
        53 => {
            if (panel.canvas.plan.count != 1 or panel.canvas.plan.items[0].kind != .branch) return error.MissingBranchPlan;
            try click(s, .{ .new_node = .merge });
            if (panel.canvas.plan.count != 2) return error.MissingMergePlan;
        },
        54 => {
            // Wait for the newly inserted node to be drawn before dragging to it.
            for (s.controls.hits.items) |hit| {
                if (hit.action == .git and hit.action.git == .step_card and hit.action.git.step_card == 1) break;
            } else return;
            try link(s, .{ .graph_pin = try graphTip(panel, "audio/live") }, .{ .step_card = 1 });
        },
        55 => try link(s, .{ .graph_pin = try graphTip(panel, "fx/delay") }, .{ .step_card = 1 }),
        56 => {
            if (panel.canvas.plan.items[1].inputCount() != 2) return error.WrongMergeArity;
            try click(s, .{ .disconnect = .{ .step = 1, .input = 0 } });
        },
        57 => {
            if (panel.canvas.plan.items[1].inputCount() != 1) return error.DisconnectFailed;
            try link(s, .{ .graph_pin = try graphTip(panel, "audio/live") }, .{ .step_card = 1 });
        },
        58 => try link(s, .{ .step_output = 1 }, .{ .step_card = 0 }),
        59 => {
            const plan = &panel.canvas.plan;
            if (plan.count != 2 or plan.items[1].inputCount() != 2 or !std.mem.eql(u8, plan.items[1].name, "mix/release"))
                return error.PlannedOutputMissing;
            if (!std.mem.eql(u8, panel.status().?.branch, branch)) return error.UnexpectedGitWrite;
            try shot(app, "git-execution-plan");
            try click(s, .{ .run_plan = plan.version });
        },
        60 => {
            const g = panel.graph() orelse return error.MissingGraph;
            const last = g.nodes[g.head.?];
            if (!panel.canvas.notice or panel.canvas.plan.count != 0 or !std.mem.eql(u8, panel.status().?.branch, "mix/release") or
                std.mem.countScalar(u8, last.parents, ' ') != 2) return error.MultiMergeFailed;
            for ([_][]const u8{ branch, "fx/delay", "audio/live" }) |name| {
                const oid = g.nodes[try graphTip(panel, name)].commit.oid;
                if (std.mem.find(u8, last.parents, oid) == null) return error.LostParent;
            }
            try shot(app, "git-plan-result");
            const b = panel.canvas.bounds;
            try events.rightClick(s, .{ .x = b.x + b.width * 0.66, .y = b.y + 66 });
        },
        61 => {
            if (panel.canvas.palette.menu == null) return error.MissingCanvasMenu;
            try shot(app, "git-node-menu");
            try click(s, .{ .menu_node = .pick });
        },
        62 => {
            if (panel.canvas.plan.current().?.kind != .pick or !panel.canvas.nodes.custom()) return error.PickNotPlaced;
            try link(s, .{ .graph_pin = try graphTip(panel, "audio/live") }, .{ .step_card = 0 });
        },
        63 => try link(s, .{ .step_output = 0 }, .{ .graph_card = try graphTip(panel, "main") }),
        64 => {
            const pick = panel.canvas.plan.current().?;
            if (pick.kind != .pick or pick.from != try graphTip(panel, "audio/live") or pick.to != try graphTip(panel, "main")) return error.PickNotConnected;
            const b = panel.canvas.bounds;
            const from = try events.target(s, .{ .git = .{ .new_node = .rebase } });
            try events.drag(s, from, .{ .x = b.x + b.width * 0.33, .y = b.y + 66 }, false);
        },
        65 => {
            if (panel.canvas.plan.count != 2 or panel.canvas.plan.current().?.kind != .rebase or !panel.canvas.nodes.places[1].moved)
                return error.DragNodeFailed;
            try link(s, .{ .graph_pin = try graphTip(panel, "fx/delay") }, .{ .step_card = 1 });
        },
        66 => try link(s, .{ .step_output = 1 }, .{ .graph_card = try graphTip(panel, "lab/spectrum") }),
        67 => {
            if (panel.canvas.plan.items[1].from != try graphTip(panel, "fx/delay") or panel.canvas.plan.items[1].to != try graphTip(panel, "lab/spectrum")) return error.RebaseNotConnected;
            _ = try events.target(s, .{ .git = .{ .run_plan = panel.canvas.plan.version } });
            try shot(app, "git-action-nodes");
            try click(s, .plan_up);
        },
        68 => {
            if (panel.canvas.plan.items[0].kind != .rebase) return error.ReorderFailed;
            try click(s, .remove_step);
        },
        69 => {
            if (panel.canvas.plan.count != 1 or panel.canvas.plan.items[0].kind != .pick) return error.DeleteStepFailed;
            try click(s, .clear_plan);
        },
        70 => {
            const target = try graphTip(panel, "lab/spectrum");
            try events.rightClick(s, try events.target(s, .{ .git = .{ .graph_card = target } }));
        },
        71 => try click(s, .{ .menu_node = .branch }),
        72 => {
            if (panel.branch_base != try graphTip(panel, "lab/spectrum")) return error.WrongPickedBranchBase;
            try events.key(s, api.VK_ESCAPE, .{});
            try click(s, .toggle_palette);
        },
        73 => {
            if (!panel.canvas.palette.collapsed or panel.branch_base != null) return error.PaletteStillOpen;
            try click(s, .toggle_palette);
        },
        74 => {
            if (panel.canvas.palette.collapsed or !std.mem.eql(u8, panel.status().?.branch, "mix/release")) return error.PreviewModifiedGit;
            app.selectItem(.doc(layer.ws.active));
            layer.frame.dock.hide(.git);
            try conflicts(app.process);
        },
        75 => {
            if (!panel.merge_open) return;
            if (panel.status().?.count(.conflicted) != 2 or layer.frame.dock.zoom != layer.frame.dock.find(.git)) return error.NoAutoMerge;
            const session = panel.mergeSession() orelse return error.NoConflictSession;
            if (session.doc.source.operation != .merge) return error.UnexpectedConflictType;
            if (!std.mem.endsWith(u8, session.doc.source.path, source)) try click(s, .{ .merge = .next_file });
        },
        76 => {
            const session = panel.mergeSession() orelse return error.MissingMeterConflict;
            if (session.doc.pending != 2 or !std.mem.endsWith(u8, session.doc.source.path, source)) return error.WrongHunks;
            const b = session.doc.blocks[session.active];
            if (std.mem.find(u8, b.left.text, "640") == null or std.mem.find(u8, b.right.text, "960") == null or std.mem.find(u8, b.result.text, "480") == null)
                return error.WrongConflictContents;
            try shot(app, "git-merge-conflicts");
            try click(s, .{ .merge = .{ .accept = .{ .index = session.active, .choice = .both } } });
        },
        77 => {
            const session = panel.mergeSession().?;
            if (session.doc.pending != 1 or session.doc.blocks[session.active].number != 2) return error.HunkNavigation;
            try click(s, .{ .merge = .undo });
            if (session.doc.pending != 2) return error.NoConflictUndo;
            const b = session.doc.blocks[session.active];
            const p = ui.Point{
                .x = session.result_box.x + session.gutter + 15,
                .y = session.result_box.y + ui.f(b.y -| session.first) * Panel.Merge.row_height + 9,
            };
            try events.click(s, p);
            try events.key(s, 'A', events.ctrl);
            try events.typeText(s, "            self.hold = 720;");
            if (std.mem.find(u8, session.doc.blocks[session.active].result.text, "720;") == null or session.canApply()) return error.NoManualEdit;
            try events.key(s, api.VK_RETURN, events.ctrl);
        },
        78 => {
            const session = panel.mergeSession().?;
            if (session.doc.pending != 1 or session.doc.blocks[session.active].number != 2) return error.NoManualResolution;
            try click(s, .{ .merge = .{ .accept = .{ .index = session.active, .choice = .right } } });
            try app.command(.theme_light);
        },
        79 => {
            const session = panel.mergeSession().?;
            if (!session.canApply()) return error.ResolutionNotReady;
            try shot(app, "git-merge-result");
            try click(s, .{ .merge = .apply });
        },
        80 => {
            try checkMergeDisk(app);
            const session = panel.mergeSession() orelse return error.NoNextFile;
            if (panel.status().?.count(.conflicted) != 1 or !std.mem.endsWith(u8, session.doc.source.path, "README.md")) return error.WrongNextFile;
            try click(s, .{ .merge = .{ .accept = .{ .index = session.active, .choice = .both } } });
        },
        81 => try click(s, .{ .merge = .apply }),
        82 => {
            const status = panel.status().?;
            if (status.count(.conflicted) != 0 or status.count(.staged) != 2 or panel.merge_open or panel.merge_finished != .merge or layer.frame.dock.zoom != null)
                return error.MergeDidNotFinish;
            try expectNotice(app, "冲突已解决并暂存", "Resolved and staged");
            if (!std.mem.eql(u8, status.history[0].subject, "Set release defaults")) return error.UnexpectedAutoCommit;
            try shot(app, "git-merge-staged");
            std.debug.print("Git conflicts OK: external merge, automatic zoom, multiple files, block navigation, manual editing, undo, staging and open buffer synchronization\n", .{});
            std.debug.print("Git native panel OK: history, graph, branch, merge, pick and rebase nodes, palette drag, context placement, plan order, three-parent merge, line attribution and unsaved rows\n", .{});
            try extendTestHistory(app);
            try app.act(.{ .git = .refresh });
        },
        83 => {
            const status = panel.status() orelse return error.MissingGitStatus;
            if (status.history.len != 20 or !status.history_more or !std.mem.eql(u8, status.history[0].subject, "Meter calibration 24")) return error.BadInitialHistory;
            try click(s, .history);
        },
        84 => {
            if (panel.tab != .history or panel.list_bounds.empty() or panel.status().?.history.len != 20) return error.AutoLoadedHistory;
            try shot(app, "git-history-first");
            for (0..5) |_| try events.wheel(s, center(panel.list_bounds), -2400);
            if (!panel.loadingHistory()) return error.HistoryNotRequested;
        },
        85 => {
            const status = panel.status() orelse return error.MissingGitStatus;
            if (status.history.len <= 20 or status.history.len > 40 or !std.mem.eql(u8, status.history[20].subject, "Meter calibration 4")) return error.BadSecondHistoryPage;
            if (panel.chosen != 0 or panel.preview() == null) return error.HistoryPageLostSelection;
            std.debug.print("Git native scroll 20 -> {d} commits with repeated wheel input OK\n", .{status.history.len});
            try events.wheel(s, center(panel.list_bounds), -120);
        },
        86 => {
            try shot(app, "git-history-next");
            try click(s, .{ .choose_commit = 20 });
        },
        87 => {
            if (panel.chosen != 20 or panel.preview() == null) return error.NoHistoryPageDiff;
            return app.command(.quit);
        },
        else => unreachable,
    }
    std.debug.print("Git stage {d} OK\n", .{stage});
    stage += 1;
    started = now;
    settled = false;
    next = now + 0.23;
    app.desk.startAnimation(now, 0.4);
    app.desk.invalidate();
}
