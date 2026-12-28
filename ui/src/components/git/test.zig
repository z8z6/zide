const std = @import("std");
const t = std.testing;
const m = @import("model.zig");
const Panel = @import("root.zig");
const ui = @import("../controls.zig");
const Draw = @import("../../draw_list.zig");
const Allocator = std.mem.Allocator;
const Env = std.process.Environ.Map;
const oid = "0123456789abcdef0123456789abcdef01234567";

test "Git porcelain preserves both sides of an edit, rename paths, conflicts and remote counts" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = "# branch.oid " ++ oid ++ "\x00# branch.head dev\x00# branch.upstream origin/dev\x00# branch.ab +8 -11\x00" ++
        "1 MM N... 100644 100644 100644 aa bb src/hello world.zig\x00" ++
        "2 R. N... 100644 100644 100644 aa bb R100 目标 文件.cpp\x00原文.cpp\x00" ++
        "? -option !.txt\x00" ++
        "u UU N... 100644 100644 100644 100644 aa bb cc merge me.html\x00";
    const result = try m.parseStatus(a, "C:/fixture", body);
    try t.expectEqualStrings("dev", result.branch);
    try t.expectEqualStrings("origin/dev", result.upstream);
    try t.expectEqual(8, result.ahead);
    try t.expectEqual(11, result.behind);
    try t.expectEqual(5, result.files.len);
    try t.expectEqual(2, result.count(.staged));
    try t.expectEqualStrings("merge me.html", result.files[0].path);
    try t.expectEqualStrings("原文.cpp", result.files[result.find("目标 文件.cpp", .staged).?].original.?);
    try t.expect(result.find("src/hello world.zig", .modified) != result.find("src/hello world.zig", .staged));
    try t.expect(!m.validName("../unsafe.txt"));
    try t.expect(!m.validName("../folder/path"));
    try t.expect(!m.validName("a/.git/HEAD"));
    try t.expect(!m.validName("a/../../file"));
    try t.expect(!m.validName(":/magic"));
    const nested = try m.parseStatus(a, ".", "? packages/another repo/\x00");
    try t.expect(nested.files[0].directory and !nested.files[0].canOpen());
    try t.expectError(error.InvalidGitPath, m.parseStatus(a, ".", "? /bad\x00"));
    try t.expectError(error.InvalidGitStatus, m.parseStatus(a, ".", "2 R. N... 1 1 1 a b R100 name"));
    const detached = try m.parseStatus(a, ".", "# branch.oid " ++ oid ++ "\x00# branch.head (detached)\x00");
    try t.expect(detached.detached);
    try t.expectEqualStrings("01234567", detached.branch);
}

test "Git unified diff respects line offsets, CRLF, empty lines and content beginning with +++" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const patch = try m.parseDiff(arena.allocator(), "diff --git a/a b/a\nindex a..b\n--- a/a\n+++ b/a\n@@ -3,2 +3,3 @@\r\n first\r\n-old\n+++i\n+\n@@ -18 +19 @@\n code\n\\ No newline at end of file\n");
    try t.expectEqual(2, patch.added);
    try t.expectEqual(1, patch.removed);
    try t.expectEqual(3, patch.rows[2].old.?);
    try t.expectEqualStrings(" first", patch.rows[2].text);
    try t.expectEqualStrings("+++i", patch.rows[4].text);
    try t.expectEqual(4, patch.rows[4].new.?);
    try t.expectEqual(18, patch.rows[7].old.?);
    try t.expectEqual(19, patch.rows[7].new.?);
    try t.expect((try m.parseDiff(arena.allocator(), "Binary files a/p and b/p differ\n")).binary);
}

fn paint(panel: *Panel, theme: @import("../../theme.zig").Theme, width: f32, height: f32, want: Panel.Action) !void {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const Kit = ui.Toolkit(Panel.Action);
    var hits = Kit.Controls{ .allocator = t.allocator };
    defer hits.deinit();
    var list = Draw.List{ .allocator = t.allocator, .theme = theme };
    defer list.deinit();
    const b = ui.rect(5, 7, width, height);
    const c = Kit.Canvas{ .clip = b, .controls = &hits, .scratch = arena.allocator(), .time = 0, .scale = 1, .list = &list };
    try panel.paint(c, b, Panel.identity);
    var seen = false;
    for (hits.hits.items) |hit| {
        try t.expectEqual(hit.bounds, hit.bounds.intersect(b));
        if (std.meta.eql(hit.action, want)) seen = true;
    }
    try t.expect(seen);
    try t.expect(list.commands.items.len > 4);
}

test "Git component renders without editor state and compact mode retains its selection" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var snapshot = Panel.Local.Task{ .io = t.io, .arena = .init(t.allocator), .req = .{ .root = "." } };
    defer snapshot.arena.deinit();
    var detail = Panel.Local.Task{ .io = t.io, .arena = .init(t.allocator), .req = .{ .root = "." } };
    defer detail.arena.deinit();
    snapshot.status = try m.parseStatus(a, "C:/fixture", "# branch.oid " ++ oid ++ "\x00# branch.head main\x00? テスト/文档 例子.txt\x00");
    snapshot.status.?.history = try m.parseHistory(a, oid ++ "\x00Zide\x002026-12-20\x00Subject\x00");
    detail.preview = try m.parseDiff(a, "@@ -1 +1 @@\n-old\n+new\n");
    var panel = Panel{ .root = "C:/fixture", .repo = &snapshot, .detail = &detail, .selected = 0, .chosen = 0 };
    try paint(&panel, .dark, 824, 271, .{ .stage = 0 });
    try paint(&panel, .light, 302, 150, .message);
    try t.expect(panel.compact);
    panel.show_detail = true;
    try paint(&panel, .dark, 257, 251, .back);
    _ = panel.activate(.back, false);
    panel.tab = .history;
    try paint(&panel, .light, 780, 224, .{ .choose_commit = 0 });
    try t.expectEqual(0, panel.chosen.?);
}

fn invoke(a: Allocator, env: *const Env, exe: []const u8, cwd: []const u8, argv: []const []const u8) ![]const u8 {
    const result = try std.process.run(a, t.io, .{
        .argv = try std.mem.concat(a, []const u8, &.{ &.{exe}, argv }),
        .cwd = .{ .path = cwd },
        .environ_map = env,
        .timeout = .{ .duration = .{ .raw = .fromSeconds(15), .clock = .awake } },
    });
    if (result.term != .exited or result.term.exited != 0) {
        std.debug.print("git fixture error {s}\n", .{result.stderr});
        return error.GitFixtureFailed;
    }
    return result.stdout;
}
fn settle(panel: *Panel, env: *const Env, dir: ?[]const u8) !void {
    for (0..100) |_| {
        _ = try panel.poll(t.allocator, t.io, env, dir, true);
        if (!panel.loading()) return;
        if (panel.active) |job| try job.done.waitTimeout(t.io, .{ .duration = .{ .raw = .fromSeconds(20), .clock = .awake } });
    }
    return error.GitTaskDidNotSettle;
}
fn ready(panel: *Panel, env: *const Env, dir: []const u8) !*const Panel.Status {
    try settle(panel, env, dir);
    if (panel.errorMessage()) |msg| {
        std.debug.print("panel status error {s}\n", .{msg});
        return error.GitUnexpectedError;
    }
    return panel.status() orelse error.GitNotLoaded;
}

fn isolated(a: Allocator, root: []const u8) !Env {
    const inherited = try t.environ.createMap(a);
    var env = Env.init(a);
    for ([_][]const u8{ "PATH", "PATHEXT", "SystemRoot", "SystemDrive", "WINDIR", "ComSpec", "ZIDE_GIT_EXE" }) |key| {
        if (inherited.get(key)) |value| try env.put(key, value);
    }
    for ([_][]const u8{ "USERPROFILE", "HOME", "XDG_CONFIG_HOME", "TEMP", "TMP" }) |key| try env.put(key, root);
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    try env.put("GIT_CONFIG_GLOBAL", try std.fs.path.join(a, &.{ root, ".fixture-config" }));
    try env.put("GIT_TERMINAL_PROMPT", "0");
    try env.put("GIT_CEILING_DIRECTORIES", std.fs.path.dirname(root).?);
    for ([_][]const u8{ "GIT_AUTHOR_NAME", "GIT_COMMITTER_NAME" }) |key| try env.put(key, "Zide Fixture");
    for ([_][]const u8{ "GIT_AUTHOR_EMAIL", "GIT_COMMITTER_EMAIL" }) |key| try env.put(key, "fixture@example.invalid");
    return env;
}

test "Git history reads twenty rows at a time, pins HEAD and stops at the last page" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const env = try isolated(a, root);
    const exe = Panel.Local.executable(a, t.io, &env) catch |err| switch (err) {
        error.GitNotFound => return error.SkipZigTest,
        else => return err,
    };
    _ = try invoke(a, &env, exe, root, &.{ "init", "-q", "--initial-branch=main", "--template=", "." });
    for (1..44) |i| {
        const subject = try std.fmt.allocPrint(a, "提交 {d}", .{i});
        _ = try invoke(a, &env, exe, root, &.{ "commit", "--allow-empty", "-q", "-m", subject });
    }
    var panel: Panel = .{};
    defer panel.deinit(t.allocator, t.io);
    var repo = try ready(&panel, &env, root);
    try t.expectEqual(20, repo.history.len);
    try t.expect(repo.history_more);
    try t.expectEqualStrings("提交 43", repo.history[0].subject);
    try t.expectEqualStrings("提交 24", repo.history[19].subject);
    _ = panel.activate(.history, false);
    _ = try ready(&panel, &env, root);
    try paint(&panel, .dark, 920, 320, .{ .choose_commit = 0 });
    const point = ui.Point{ .x = ui.cx(panel.list_bounds), .y = ui.cy(panel.list_bounds) };
    panel.wheel(.{ .x = ui.cx(panel.diff_bounds), .y = ui.cy(panel.diff_bounds) }, 200);
    panel.wheel(point, 1);
    try t.expect(!panel.loadingHistory());
    // A new HEAD between requests must not shift the page or duplicate a row.
    _ = try invoke(a, &env, exe, root, &.{ "commit", "--allow-empty", "-q", "-m", "New tip" });
    _ = panel.activate(.{ .choose_commit = 4 }, false);
    panel.wheel(point, 200);
    const first = panel.list_first;
    try t.expect(panel.loadingHistory());
    for (0..8) |_| panel.wheel(point, 2);
    _ = try panel.poll(t.allocator, t.io, &env, root, true);
    try t.expectEqual(.details, panel.active.?.req.op);
    repo = try ready(&panel, &env, root);
    try t.expectEqual(40, repo.history.len);
    try t.expectEqual(first, panel.list_first);
    try t.expectEqual(4, panel.chosen.?);
    const diff = panel.preview() orelse return error.MissingCommitPreview;
    try t.expectEqualStrings("提交 23", repo.history[20].subject);
    panel.wheel(point, 200);
    _ = try panel.poll(t.allocator, t.io, &env, root, true);
    try t.expectEqual(.history_page, panel.active.?.req.op);
    try t.expectEqual(40, panel.active.?.req.index);
    for (0..8) |_| panel.wheel(point, 2);
    repo = try ready(&panel, &env, root);
    try t.expectEqual(43, repo.history.len);
    try t.expect(!repo.history_more and panel.preview().? == diff);
    for (repo.history, 0..) |commit, i| {
        try t.expectEqualStrings(try std.fmt.allocPrint(a, "提交 {d}", .{43 - i}), commit.subject);
    }
    panel.wheel(point, 200);
    try t.expect(!panel.loading());
    try paint(&panel, .light, 920, 320, .{ .choose_commit = 42 });
    _ = panel.activate(.{ .choose_commit = 42 }, false);
    _ = try ready(&panel, &env, root);
    try t.expect(panel.preview() != null and panel.chosen == 42);
    _ = panel.activate(.refresh, false);
    repo = try ready(&panel, &env, root);
    try t.expectEqual(20, repo.history.len);
    try t.expectEqualStrings("New tip", repo.history[0].subject);
    try t.expectEqual(0, panel.list_first);
    panel.wheel(point, 200);
    _ = try panel.poll(t.allocator, t.io, &env, root, true);
    _ = panel.activate(.changes, false);
    repo = try ready(&panel, &env, root);
    try t.expectEqual(20, repo.history.len);
    try t.expect(!panel.loadingHistory());

    // Reopening while a page is in flight must start at the newest 20.
    _ = panel.activate(.history, false);
    _ = try ready(&panel, &env, root);
    panel.wheel(point, 200);
    _ = try panel.poll(t.allocator, t.io, &env, root, true);
    try t.expectEqual(.history_page, panel.active.?.req.op);
    _ = try panel.poll(t.allocator, t.io, &env, root, false);
    repo = try ready(&panel, &env, root);
    try t.expectEqual(20, repo.history.len);
    try t.expectEqual(0, panel.list_first);

    // The graph has its own explicit expansion. It must not eagerly
    // expand the history list or fetch another history page.
    _ = panel.activate(.graph, false);
    _ = try ready(&panel, &env, root);
    try t.expectEqual(20, panel.graph().?.nodes.len);
    try t.expect(panel.graph().?.more);
    _ = panel.activate(.graph_more, false);
    _ = try ready(&panel, &env, root);
    try t.expectEqual(40, panel.graph().?.nodes.len);
    try t.expect(panel.graph().?.more);
    _ = panel.activate(.graph_more, false);
    repo = try ready(&panel, &env, root);
    try t.expectEqual(44, panel.graph().?.nodes.len);
    try t.expect(!panel.graph().?.more);
    try t.expectEqual(20, repo.history.len);
    _ = try panel.poll(t.allocator, t.io, &env, root, false);
    _ = try ready(&panel, &env, root);
    try t.expectEqual(20, panel.graph().?.nodes.len);
    try t.expect(panel.graph().?.more);
}

test "Git panel runs real local Git on an isolated temporary repo with no global configuration" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const env = try isolated(a, root);
    const exe = Panel.Local.executable(a, t.io, &env) catch |err| switch (err) {
        error.GitNotFound => return error.SkipZigTest,
        else => return err,
    };
    var panel: Panel = .{};
    defer panel.deinit(t.allocator, t.io);
    _ = try panel.poll(t.allocator, t.io, &env, root, false);
    try t.expect(!panel.loading() and panel.status() == null);
    try settle(&panel, &env, root);
    try t.expect(panel.errorMessage() != null and panel.status() == null);
    try paint(&panel, .dark, 710, 218, .refresh);
    _ = try invoke(a, &env, exe, root, &.{ "init", "-q", "--initial-branch=local-main", "--template=", "." });
    const file = "-[set] & 中文 name.txt";
    try tmp.dir.writeFile(t.io, .{ .sub_path = file, .data = "first\nvalue\n" });
    _ = panel.activate(.refresh, false);
    var s = try ready(&panel, &env, root);
    try t.expectEqualStrings("local-main", s.branch);
    try t.expectEqual(1, s.files.len);
    try t.expectEqualStrings(file, s.files[0].path);
    try t.expectEqual(2, panel.preview().?.added);
    try t.expectEqualStrings(s.files[0].absolute, panel.activate(.{ .select = 0 }, true).?);
    _ = panel.activate(.{ .stage = 0 }, false);
    s = try ready(&panel, &env, root);
    try t.expectEqual(1, s.count(.staged));
    _ = panel.activate(.{ .unstage = 0 }, false);
    s = try ready(&panel, &env, root);
    try t.expectEqual(1, s.count(.untracked));
    try t.expectEqualStrings("first\nvalue\n", try tmp.dir.readFileAlloc(t.io, file, a, .limited(1024)));
    _ = panel.activate(.{ .stage = 0 }, false);
    s = try ready(&panel, &env, root);
    try t.expect(!panel.canCommit());
    _ = panel.activate(.message, false);
    try panel.typeText(t.allocator, "initial 中文 & commit");
    _ = panel.activate(.commit, false);
    try t.expect(panel.confirming and !panel.loading() and s.history.len == 0);
    _ = panel.activate(.confirm_commit, false);
    s = try ready(&panel, &env, root);
    try t.expectEqual(0, s.files.len);
    try t.expectEqual(1, s.history.len);
    try t.expectEqualStrings("initial 中文 & commit", s.history[0].subject);
    // Use the open buffer, including an insertion above the requested row.
    // The test file name also contains a leading option, brackets and spaces.
    const path = try std.fs.path.join(a, &.{ root, file });
    const blame = try Panel.Blame.read(a, t.allocator, t.io, &env, path, "unsaved\nfirst\nvalue\n", 1);
    try t.expect(blame.get(0).?.uncommitted());
    try t.expectEqualStrings(s.history[0].short(), blame.get(1).?.hash);
    try t.expectEqualStrings(s.history[0].author, blame.get(2).?.author);
    try t.expect(blame.get(3) == null);
    try t.expectEqualStrings("first\nvalue\n", try tmp.dir.readFileAlloc(t.io, file, a, .limited(1024)));
    _ = panel.activate(.history, false);
    _ = try panel.poll(t.allocator, t.io, &env, root, true);
    _ = panel.activate(.changes, false);
    _ = try ready(&panel, &env, root);
    try t.expect(panel.preview() == null);
    _ = panel.activate(.history, false);
    _ = try ready(&panel, &env, root);
    try t.expectEqual(2, panel.preview().?.added);
    _ = panel.activate(.changes, false);
    try tmp.dir.writeFile(t.io, .{ .sub_path = file, .data = "changed\nvalue\n" });
    _ = panel.activate(.refresh, false);
    s = try ready(&panel, &env, root);
    try t.expectEqual(1, s.count(.modified));
    try t.expectEqual(1, panel.preview().?.added);
    try t.expectEqual(1, panel.preview().?.removed);
    _ = panel.activate(.{ .stage = 0 }, false);
    _ = try ready(&panel, &env, root);
    try tmp.dir.writeFile(t.io, .{ .sub_path = file, .data = "changed again\nvalue\n" });
    _ = panel.activate(.refresh, false);
    s = try ready(&panel, &env, root);
    try t.expectEqual(2, s.files.len);
    try t.expectEqual(1, s.count(.modified));
    try t.expectEqual(1, s.count(.staged));
    _ = panel.activate(.{ .unstage = s.find(file, .staged).? }, false);
    s = try ready(&panel, &env, root);
    try t.expectEqual(0, s.count(.staged));
    try t.expectEqualStrings("changed again\nvalue\n", try tmp.dir.readFileAlloc(t.io, file, a, .limited(1024)));
    // Simulate a separate terminal changing the index after the user has
    // reviewed the staged set, but before the confirmation reaches Git.
    _ = panel.activate(.{ .stage = 0 }, false);
    _ = try ready(&panel, &env, root);
    _ = panel.activate(.message, false);
    try panel.typeText(t.allocator, "must not commit a changed index");
    _ = panel.activate(.commit, false);
    try t.expect(panel.confirming);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "another.txt", .data = "other staged work\n" });
    _ = try invoke(a, &env, exe, root, &.{ "add", "--", "another.txt" });
    _ = panel.activate(.confirm_commit, false);
    try settle(&panel, &env, root);
    try t.expectEqual(error.StaleGitIndex, panel.problem.?.failure.?);
    try t.expectEqualStrings("1", std.mem.trim(u8, try invoke(a, &env, exe, root, &.{ "rev-list", "--count", "HEAD" }), " \r\n"));
    _ = panel.activate(.refresh, false);
    s = try ready(&panel, &env, root);
    try t.expectEqual(2, s.count(.staged));
    try t.expectEqualStrings("must not commit a changed index", panel.field.value());
    // A pending selection cannot leak the previous preview when a newer
    // selection arrives while the worker reads its diff.
    _ = panel.activate(.{ .select = 0 }, false);
    _ = try panel.poll(t.allocator, t.io, &env, root, true);
    const last = s.find("another.txt", .staged).?;
    _ = panel.activate(.{ .select = last }, false);
    _ = try ready(&panel, &env, root);
    try t.expectEqual(last, panel.selected.?);
    try t.expectEqualStrings("+other staged work", panel.preview().?.rows[panel.preview().?.rows.len - 1].text);
    try settle(&panel, &env, null);
    try t.expect(panel.status() == null and panel.errorMessage() == null);
}

test "Git preview handles an unmerged index, local upstream counts and a renamed path" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const env = try isolated(a, root);
    const exe = Panel.Local.executable(a, t.io, &env) catch |err| switch (err) {
        error.GitNotFound => return error.SkipZigTest,
        else => return err,
    };
    _ = try invoke(a, &env, exe, root, &.{ "init", "-q", "--initial-branch=studio", "--template=", "." });
    const name = "sound track.md";
    for ([_][]const u8{ "baseline\n", "other\n", "local\n" }, 0..) |data, i| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = data });
        _ = try invoke(a, &env, exe, root, &.{ "add", "--", name });
        _ = try invoke(a, &env, exe, root, &.{ "commit", "-q", "-m", "Add a snapshot" });
        if (i == 0) _ = try invoke(a, &env, exe, root, &.{ "branch", "baseline" });
    }
    _ = try invoke(a, &env, exe, root, &.{ "branch", "--set-upstream-to=baseline", "studio" });
    // Construct an unmerged index without switching branches or touching
    // any external repository. Stage 2 is local and stage 3 is other.
    _ = try invoke(a, &env, exe, root, &.{ "read-tree", "-i", "-m", "HEAD~2", "HEAD", "HEAD~1" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = "<<<<<<<\nlocal\n=======\nother\n>>>>>>>\n" });
    var panel: Panel = .{};
    defer panel.deinit(t.allocator, t.io);
    var s = try ready(&panel, &env, root);
    try t.expectEqualStrings("baseline", s.upstream);
    try t.expectEqual(2, s.ahead);
    try t.expectEqual(0, s.behind);
    try t.expectEqual(1, s.count(.conflicted));
    try t.expect(!panel.canCommit());
    const merge = panel.mergeSession() orelse return error.NoMerge;
    try t.expectEqual(1, merge.doc.pending);
    try t.expectEqualStrings("local\n", merge.doc.blocks[0].left.text);
    try t.expectEqualStrings("other\n", merge.doc.blocks[0].right.text);
    try t.expectEqualStrings("baseline\n", merge.doc.source.base.?);
    try paint(&panel, .light, 1050, 500, .{ .merge = .editor });
    try paint(&panel, .dark, 400, 236, .{ .merge = .{ .accept = .{ .index = 0, .choice = .both } } });
    _ = panel.activate(.{ .merge = .apply }, false);
    try t.expect(!panel.loading());
    _ = panel.activate(.{ .merge = .{ .accept = .{ .index = 0, .choice = .left } } }, false);
    try t.expect(merge.canApply());
    try paint(&panel, .dark, 800, 300, .{ .merge = .apply });
    try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = "external edit\n" });
    _ = panel.activate(.{ .merge = .apply }, false);
    try settle(&panel, &env, root);
    try t.expectEqual(error.MergeFileChanged, panel.problem.?.failure.?);
    try t.expectEqualStrings("external edit\n", try tmp.dir.readFileAlloc(t.io, name, a, .limited(128)));
    try t.expect(panel.mergeSession() == merge);
    _ = panel.activate(.{ .merge = .reload }, false);
    try t.expectEqual(.reload, merge.confirming.?);
    _ = panel.activate(.{ .merge = .confirm }, false);
    try settle(&panel, &env, root);
    try t.expect(panel.mergeSession().?.doc.whole_file);
    try t.expectEqualStrings("external edit\n", panel.mergeSession().?.doc.blocks[0].result.text);
    _ = panel.activate(.{ .merge = .{ .accept = .{ .index = 0, .choice = .left } } }, false);
    _ = panel.activate(.{ .merge = .apply }, false);
    s = try ready(&panel, &env, root);
    try t.expect(!panel.merge_open);
    try t.expectEqual(0, s.files.len);
    const target = "旁白 01.md";
    _ = try invoke(a, &env, exe, root, &.{ "mv", "--", name, target });
    _ = panel.activate(.refresh, false);
    s = try ready(&panel, &env, root);
    const id = s.find(target, .staged).?;
    try t.expectEqualStrings(name, s.files[id].original.?);
    _ = panel.activate(.{ .unstage = id }, false);
    s = try ready(&panel, &env, root);
    try t.expectEqual(0, s.count(.staged));
    try t.expect(s.find(name, .modified) != null and s.find(target, .untracked) != null);
    try t.expectEqualStrings("local\n", try tmp.dir.readFileAlloc(t.io, target, a, .limited(32)));
}

test "Git graph keeps each edge until its parent, reserves HEAD and parses ref names without punctuation heuristics" {
    const G = Panel.Graph;
    const a1 = "1111111111111111111111111111111111111111";
    const a2 = "2222222222222222222222222222222222222222";
    const a3 = "3333333333333333333333333333333333333333";
    const a4 = "4444444444444444444444444444444444444444";
    const a5 = "5555555555555555555555555555555555555555";
    const end = "\x00A\x002026-12-25\x00Message\x00";
    const log = a1 ++ "\x00" ++ a5 ++ end ++
        a2 ++ "\x00" ++ a4 ++ " " ++ a3 ++ end ++
        a3 ++ "\x00" ++ a5 ++ end ++
        a4 ++ "\x00" ++ a5 ++ end ++
        a5 ++ "\x00" ++ end;
    const refs = a2 ++ "\x00\x00refs/heads/topic,二\x00\x00\n" ++
        a2 ++ "\x00\x00refs/heads/main\x00\x00\n" ++
        a2 ++ "\x00\x00refs/remotes/origin/HEAD\x00refs/remotes/origin/main\x00\n" ++
        a4 ++ "\x00\x00refs/remotes/origin/main\x00\x00\n" ++
        oid ++ "\x00" ++ a5 ++ "\x00refs/tags/v1\x00\x00\n";
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const status = Panel.Status{ .root = ".", .head = a2, .branch = "main" };
    const g = try G.parse(a, &status, .all, 6, log, refs);
    try t.expectEqual(5, g.nodes.len);
    try t.expectEqual(5, g.links.len);
    try t.expectEqual(1, g.head.?);
    try t.expect(g.nodes[1].merge());
    try t.expectEqual(0, g.nodes[1].lane);
    try t.expectEqual(0, g.nodes[3].lane);
    try t.expectEqual(0, g.nodes[4].lane);
    try t.expectEqual(3, g.lanes);
    try t.expect(g.nodes[2].lane != g.nodes[0].lane);
    try t.expectEqual(2, g.nodes[1].refs.len);
    try t.expectEqual(.current, g.nodes[1].refs[0].kind);
    try t.expectEqualStrings("topic,二", g.nodes[1].refs[1].name);
    try t.expectEqual(.remote, g.nodes[3].refs[0].kind);
    try t.expectEqual(.tag, g.nodes[4].refs[0].kind);
    for (g.links, 0..) |edge, i| {
        try t.expect(edge.from < edge.to);
        for (g.links[0..i]) |other| {
            if (edge.lane == other.lane) try t.expect(other.to <= edge.from);
        }
    }
    const part = try G.parse(a, &status, .all, 3, log, refs);
    try t.expect(part.more);
    try t.expectEqual(3, part.nodes.len);
    try t.expectEqual(3, part.links[0].to);
    try t.expect(!(try G.parse(a, &status, .all, 5, log, refs)).more);
    try t.expect((try G.parse(a, &status, .current, 1, a2 ++ "\x00" ++ a4 ++ end, "")).more);
    try t.expect((try G.parse(a, &status, .all, 1, a2 ++ "\x00" ++ end, refs)).more);
    try t.expect(!(try G.parse(a, &status, .current, 1, a2 ++ "\x00" ++ end, refs)).more);
    try t.expectError(error.InvalidGitLog, G.parse(a, &status, .all, 6, a1 ++ "\x00" ++ a1 ++ end, ""));
    try t.expectError(error.InvalidGitLog, G.parse(a, &status, .all, 6, a1 ++ "\x00BAD" ++ end, ""));
    try t.expectError(error.InvalidGitLog, G.parse(a, &status, .all, 6, a1 ++ "\x00" ++ end ++ a1 ++ "\x00" ++ end, ""));
}

test "Git graph reads unborn, diverged, tagged and detached local refs and previews a non-HEAD commit" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const env = try isolated(a, root);
    const exe = Panel.Local.executable(a, t.io, &env) catch |err| switch (err) {
        error.GitNotFound => return error.SkipZigTest,
        else => return err,
    };
    _ = try invoke(a, &env, exe, root, &.{ "init", "-q", "--initial-branch=main", "--template=", "." });
    var panel: Panel = .{};
    defer panel.deinit(t.allocator, t.io);
    _ = try ready(&panel, &env, root);
    try t.expect(panel.graph() == null);
    _ = panel.activate(.graph, false);
    _ = try ready(&panel, &env, root);
    try t.expectEqual(0, panel.graph().?.nodes.len);
    _ = try invoke(a, &env, exe, root, &.{ "commit", "--allow-empty", "-q", "-m", "Base" });
    _ = try invoke(a, &env, exe, root, &.{ "tag", "-a", "v0.1", "-m", "Annotated" });
    _ = try invoke(a, &env, exe, root, &.{ "checkout", "-q", "-b", "topic,二" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "tone.txt", .data = "fresh\n" });
    _ = try invoke(a, &env, exe, root, &.{ "add", "--", "tone.txt" });
    _ = try invoke(a, &env, exe, root, &.{ "commit", "-q", "-m", "Unmerged" });
    _ = try invoke(a, &env, exe, root, &.{ "update-ref", "refs/remotes/origin/topic", "HEAD" });
    _ = try invoke(a, &env, exe, root, &.{ "checkout", "-q", "main" });
    _ = try invoke(a, &env, exe, root, &.{ "commit", "--allow-empty", "-q", "-m", "Main" });
    _ = panel.activate(.refresh, false);
    _ = try ready(&panel, &env, root);
    const graph = panel.graph().?;
    try t.expectEqual(3, graph.nodes.len);
    try t.expectEqual(2, graph.lanes);
    try t.expectEqual(.tag, graph.nodes[2].refs[0].kind);
    const other = if (graph.head.? == 0) @as(usize, 1) else 0;
    try t.expectEqual(2, graph.nodes[other].refs.len);
    try t.expectEqualStrings("topic,二", graph.nodes[other].refs[0].name);
    try t.expectEqual(.remote, graph.nodes[other].refs[1].kind);
    const select = Panel.Action{ .choose_node = other };
    try paint(&panel, .light, 840, 230, select);
    try paint(&panel, .dark, 260, 180, select);
    _ = panel.activate(select, false);
    _ = try ready(&panel, &env, root);
    try t.expectEqual(1, panel.preview().?.added);
    try t.expectEqualStrings("Unmerged", panel.graphCommit().?.subject);
    try paint(&panel, .dark, 260, 180, .back);
    try paint(&panel, .light, 870, 220, .back);
    _ = panel.activate(.back, false);
    _ = panel.activate(.graph_scope, false);
    _ = try ready(&panel, &env, root);
    try t.expectEqual(.current, panel.graph().?.scope);
    try t.expectEqual(2, panel.graph().?.nodes.len);
    try t.expectEqualStrings("Main", panel.graphCommit().?.subject);
    _ = panel.activate(.graph_scope, false);
    _ = try panel.poll(t.allocator, t.io, &env, root, true);
    _ = panel.activate(.history, false);
    _ = try ready(&panel, &env, root);
    try t.expectEqual(.history, panel.tab);
    try t.expectEqual(0, panel.preview().?.added);
    _ = try invoke(a, &env, exe, root, &.{ "checkout", "-q", "--detach", "v0.1" });
    _ = panel.activate(.refresh, false);
    _ = try ready(&panel, &env, root);
    _ = panel.activate(.graph, false);
    _ = try ready(&panel, &env, root);
    try t.expect(panel.status().?.detached);
    try t.expectEqual(2, panel.graph().?.head.?);
    try t.expectEqual(0, panel.graph().?.nodes[2].lane);
    try t.expectEqualStrings("Base", panel.graphCommit().?.subject);
}

fn branchIndex(g: *const Panel.Graph, name: []const u8) !usize {
    for (g.nodes, 0..) |*node, i| for (node.refs) |ref| {
        if ((ref.kind == .current or ref.kind == .local) and std.mem.eql(u8, ref.name, name)) return i;
    };
    return error.MissingLocalTip;
}

fn drawEdit(panel: *Panel, kind: Panel.Plan.Kind, source: []const u8, target: []const u8) !Panel.Plan.Edit {
    _ = panel.activate(.graph_fit, false);
    const g = panel.graph().?;
    const from = try branchIndex(g, source);
    const to = try branchIndex(g, target);
    const a = panel.canvas.box(g, from);
    const b = panel.canvas.box(g, to);
    const src = ui.Point{ .x = ui.cx(a), .y = ui.cy(a) };
    const dst = ui.Point{ .x = ui.cx(b), .y = ui.cy(b) };
    if (kind == .pick) {
        _ = panel.activate(.{ .new_node = .pick }, false);
        try paint(panel, .light, 1580, 645, .{ .step_output = 0 });
        const nodes = @import("operation_nodes.zig");
        const box = nodes.box(&panel.canvas, 0);
        const in = panel.canvas.box(g, from);
        panel.press(.{ .graph_pin = from }, .{ .x = ui.cx(in), .y = ui.cy(in) }, false);
        try t.expect(try panel.release(t.allocator, .{ .x = ui.cx(box), .y = ui.cy(box) }));
        try paint(panel, .dark, 1580, 645, .{ .step_output = 0 });
        const out = panel.canvas.box(g, to);
        panel.press(.{ .step_output = 0 }, nodes.output(&panel.canvas, 0), false);
        try t.expect(try panel.release(t.allocator, .{ .x = ui.cx(out), .y = ui.cy(out) }));
    } else {
        panel.press(if (kind == .rebase) .{ .graph_card = from } else .{ .graph_pin = from }, src, kind == .rebase);
        panel.drag(dst);
        try t.expect(try panel.release(t.allocator, dst));
    }
    const edit = panel.canvas.plan.current() orelse return error.MissingEdit;
    try t.expectEqual(kind, edit.kind);
    try t.expectEqual(from, edit.from);
    try t.expectEqual(to, edit.to);
    try t.expect(!panel.loading());
    try paint(panel, .dark, 1580, 645, .{ .run_plan = panel.canvas.plan.version });
    return edit;
}

test "Git canvas gestures only preview and explicit execution verifies merge parents, picked files, rebase backup and stale state" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const env = try isolated(a, root);
    const exe = Panel.Local.executable(a, t.io, &env) catch |err| switch (err) {
        error.GitNotFound => return error.SkipZigTest,
        else => return err,
    };
    const review = "review-'mix";
    _ = try invoke(a, &env, exe, root, &.{ "init", "-q", "--initial-branch=main", "--template=", "." });
    _ = try invoke(a, &env, exe, root, &.{ "commit", "--allow-empty", "-q", "-m", "Base" });
    for ([_][]const u8{ "feature", review, "main" }, [_][]const u8{ "gain.txt", "mix.txt", "peak.txt" }) |branch, file| {
        if (std.mem.eql(u8, branch, "main")) {
            _ = try invoke(a, &env, exe, root, &.{ "checkout", "-q", "main" });
        } else _ = try invoke(a, &env, exe, root, &.{ "checkout", "-q", "-b", branch, "main" });
        try tmp.dir.writeFile(t.io, .{ .sub_path = file, .data = "hello\n" });
        _ = try invoke(a, &env, exe, root, &.{ "add", "--", file });
        _ = try invoke(a, &env, exe, root, &.{ "commit", "-q", "-m", file });
    }
    var panel: Panel = .{};
    defer panel.deinit(t.allocator, t.io);
    _ = try ready(&panel, &env, root);
    _ = panel.activate(.graph, false);
    _ = try ready(&panel, &env, root);
    _ = panel.activate(.graph_canvas, false);
    try paint(&panel, .dark, 1580, 645, .graph_pan);
    const rebase = try drawEdit(&panel, .rebase, review, "main");
    const plan = try Panel.Plan.resolve(panel.graph().?, panel.status().?, rebase);
    const args = (try plan.arguments(a, .switch_branch)).?;
    try t.expectEqualStrings("git switch --no-guess -- 'review-''mix'", try Panel.Plan.formatCommand(a, args));
    const old = try a.dupe(u8, plan.branch.oid);
    const saved = try plan.backupName(a);
    const base = try a.dupe(u8, panel.status().?.head);
    try t.expect(panel.escape());
    _ = panel.activate(.{ .run_plan = panel.canvas.plan.version }, false);
    try t.expect(!panel.loading());
    _ = try drawEdit(&panel, .rebase, review, "main");
    _ = panel.activate(.{ .run_plan = panel.canvas.plan.version }, false);
    try t.expect(panel.mutating());
    const s = try ready(&panel, &env, root);
    try t.expectEqualStrings(review, s.branch);
    try t.expect(!std.mem.eql(u8, old, s.head));
    try t.expectEqualStrings(old, std.mem.trimEnd(u8, try invoke(a, &env, exe, root, &.{ "rev-parse", saved }), "\r\n"));
    try t.expectEqualStrings(base, std.mem.trimEnd(u8, try invoke(a, &env, exe, root, &.{ "rev-parse", "HEAD^" }), "\r\n"));
    _ = try drawEdit(&panel, .pick, "feature", review);
    _ = panel.activate(.{ .run_plan = panel.canvas.plan.version }, false);
    _ = try ready(&panel, &env, root);
    try t.expectEqualStrings("hello\n", try tmp.dir.readFileAlloc(t.io, "gain.txt", a, .limited(256)));
    try t.expectEqualStrings("gain.txt", panel.status().?.history[0].subject);
    _ = try drawEdit(&panel, .merge, "feature", "main");
    _ = panel.activate(.{ .run_plan = panel.canvas.plan.version }, false);
    _ = try ready(&panel, &env, root);
    try t.expectEqualStrings("main", panel.status().?.branch);
    const merged = panel.graph().?.nodes[panel.graph().?.head.?];
    try t.expect(merged.merge());
    const feature = panel.graph().?.nodes[try branchIndex(panel.graph().?, "feature")];
    try t.expectEqualStrings(try std.fmt.allocPrint(a, "{s} {s}", .{ base, feature.commit.oid }), merged.parents);
    const expected = try a.dupe(u8, panel.status().?.head);
    _ = try drawEdit(&panel, .merge, review, "main");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "in-progress.txt", .data = "keep\n" });
    _ = panel.activate(.{ .run_plan = panel.canvas.plan.version }, false);
    try settle(&panel, &env, root);
    try t.expectEqual(error.StaleGitIndex, panel.repo.?.edit_error.?);
    try t.expect(panel.errorMessage() != null);
    try t.expectEqualStrings(expected, panel.status().?.head);
    try t.expectEqualStrings("keep\n", try tmp.dir.readFileAlloc(t.io, "in-progress.txt", a, .limited(256)));
}

test "plan preflights the final source and stops on a conflict without touching later refs" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const env = try isolated(a, root);
    const exe = Panel.Local.executable(a, t.io, &env) catch |err| switch (err) {
        error.GitNotFound => return error.SkipZigTest,
        else => return err,
    };
    _ = try invoke(a, &env, exe, root, &.{ "init", "-q", "--initial-branch=main", "--template=", "." });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "common.txt", .data = "base\n" });
    _ = try invoke(a, &env, exe, root, &.{ "add", "common.txt" });
    _ = try invoke(a, &env, exe, root, &.{ "commit", "-q", "-m", "Base" });
    _ = try invoke(a, &env, exe, root, &.{ "switch", "-qc", "feature" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "common.txt", .data = "feature\n" });
    _ = try invoke(a, &env, exe, root, &.{ "commit", "-aq", "-m", "Feature" });
    _ = try invoke(a, &env, exe, root, &.{ "switch", "-q", "main" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "common.txt", .data = "main\n" });
    _ = try invoke(a, &env, exe, root, &.{ "commit", "-aq", "-m", "Main" });
    var panel: Panel = .{};
    defer panel.deinit(t.allocator, t.io);
    _ = try ready(&panel, &env, root);
    _ = panel.activate(.graph, false);
    _ = try ready(&panel, &env, root);
    _ = panel.activate(.graph_canvas, false);
    const queue = &panel.canvas.plan;
    const feature = try branchIndex(panel.graph().?, "feature");
    const actual_oid = try a.dupe(u8, panel.graph().?.nodes[feature].commit.oid);
    const original = try a.dupe(u8, panel.status().?.head);
    _ = panel.activate(.{ .new_node = .branch }, false);
    try panel.typeText(t.allocator, "review/分支");
    _ = panel.activate(.create_branch, false);
    const first = queue.version;
    try queue.add(t.allocator, panel.graph().?, panel.status().?, .{ .kind = .merge, .from = feature, .to = panel.graph().?.head.? });
    _ = panel.activate(.{ .run_plan = first }, false);
    try t.expect(!panel.loading());
    // A different process advanced a source referenced by the second step.
    _ = try invoke(a, &env, exe, root, &.{ "update-ref", "refs/heads/feature", original, actual_oid });
    _ = panel.activate(.{ .run_plan = queue.version }, false);
    try settle(&panel, &env, root);
    try t.expectEqual(error.StaleGitIndex, panel.repo.?.edit_error.?);
    try t.expectEqual(0, panel.repo.?.completed.load(.acquire));
    try t.expectEqualStrings("", try invoke(a, &env, exe, root, &.{ "branch", "--list", "review/*" }));
    _ = try invoke(a, &env, exe, root, &.{ "update-ref", "refs/heads/feature", actual_oid, original });
    _ = panel.activate(.refresh, false);
    _ = try ready(&panel, &env, root);
    const g = panel.graph().?;
    const s = panel.status().?;
    try queue.newBranch(t.allocator, g, s, g.head.?, "review/分支");
    try queue.add(t.allocator, g, s, .{ .kind = .merge, .from = try branchIndex(g, "feature"), .to = g.head.? });
    try queue.newBranch(t.allocator, g, s, g.head.?, "skipped");
    try paint(&panel, .light, 620, 380, .plan_up);
    try paint(&panel, .dark, 311, 195, .{ .run_plan = queue.version });
    _ = panel.activate(.{ .run_plan = queue.version }, false);
    try settle(&panel, &env, root);
    try t.expect(panel.edit_failed and panel.errorMessage() != null);
    try t.expectEqual(1, panel.repo.?.completed.load(.acquire));
    try t.expectEqual(3, panel.repo.?.plan_total);
    try t.expectEqualStrings(original, panel.status().?.head);
    try t.expectEqual(1, panel.status().?.count(.conflicted));
    try t.expectEqualStrings(original, std.mem.trimEnd(u8, try invoke(a, &env, exe, root, &.{ "rev-parse", "refs/heads/review/分支" }), "\r\n"));
    try t.expectEqualStrings("", try invoke(a, &env, exe, root, &.{ "branch", "--list", "skipped" }));
    try t.expectEqualStrings(actual_oid, std.mem.trimEnd(u8, try invoke(a, &env, exe, root, &.{ "rev-parse", "MERGE_HEAD" }), "\r\n"));
    try t.expectEqual(.merge, panel.mergeSession().?.doc.source.operation);
    try t.expect(panel.reveal_merge and panel.merge_open);
    _ = panel.activate(.{ .merge = .back }, false);
    try settle(&panel, &env, root);
    try paint(&panel, .dark, 580, 280, .dismiss);
}
