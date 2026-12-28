const std = @import("std");
const win = @import("win").api;
const ui = @import("zide_ui");
const Terminal = ui.Terminal;

fn identity(action: Terminal.Action) Terminal.Action {
    return action;
}
fn checkView(a: std.mem.Allocator, term: *Terminal) !void {
    const Kit = ui.controls.Toolkit(Terminal.Action);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var list: ui.Draw.List = .{ .allocator = a };
    defer list.deinit();
    var controls: Kit.Controls = .{ .allocator = a };
    defer controls.deinit();
    const bounds = ui.controls.rect(0, 0, 510, 380);
    const c: Kit.Canvas = .{ .list = &list, .scratch = arena.allocator(), .controls = &controls, .clip = bounds, .time = 0, .scale = 1 };
    try term.paint(c, bounds, true, identity);
    if (term.visible != 2 or term.rail.width != 40) return error.BadSplit;
    for (controls.hits.items) |hit| {
        if (hit.action == .choose and hit.action.choose == 0) {
            try term.activate(a, "", hit.action);
            if (term.sessions.active != 0) return error.BadSelection;
            return;
        }
    }
    return error.MissingSession;
}

fn waitFor(p: anytype, expected: []const u8) !void {
    var buf: [32768]u8 = undefined;
    var n: usize = 0;
    const start = win.GetTickCount64();
    while (win.GetTickCount64() - start < 7000) {
        const got = p.receive(buf[n..]);
        n += got;
        if (std.mem.find(u8, buf[0..n], expected) != null) return;
        if (n == buf.len) break;
        win.Sleep(10);
    }
    std.debug.print("Terminal did not produce {s}. Received {d} bytes, exit={any}\n", .{ expected, n, p.exitCode() });
    return error.TerminalTimeout;
}
pub fn main(t: std.process.Init) !void {
    const a = t.gpa;
    const cwd = try std.process.currentPathAlloc(t.io, a);
    defer a.free(cwd);
    var term: Terminal = .{};
    defer term.deinit(a);
    try term.activate(a, cwd, .{ .open = .cmd });
    const cmd = term.sessions.current().?.pty;
    try term.activate(a, cwd, .{ .open = .powershell });
    const ps = term.sessions.current().?.pty;
    try waitFor(cmd, ">");
    try cmd.send("set ZIDE_PROBE=OK\recho CMD_%ZIDE_PROBE%\r");
    try waitFor(cmd, "CMD_OK");
    try waitFor(ps, "PS ");
    try ps.send("Write-Output ('PWSH_' + (21 * 2))\r");
    try waitFor(ps, "PWSH_42");
    try cmd.resize(84, 8);
    try ps.resize(103, 18);
    try cmd.send("echo RESIZE_%ZIDE_PROBE%\r");
    try waitFor(cmd, "RESIZE_OK");
    try term.activate(a, cwd, .split);
    try checkView(a, &term);
    try ps.send("exit 7\r");
    const start = win.GetTickCount64();
    while (ps.exitCode() == null and win.GetTickCount64() - start < 5000) win.Sleep(10);
    if (ps.exitCode() != 7 or cmd.exitCode() != null) return error.WrongExit;
    _ = try term.poll();
    term.step(false);
    const split = term.captureView(true);
    if (split.selection.active != 2 or split.selection.partner != 1) return error.BadPair;
    try term.sessions.restart(a);
    try waitFor(term.sessions.current().?.pty, "PS ");
    if (!std.meta.eql(split, term.captureView(true))) return error.RestartChangedView;

    // Closing the active shell from another view must not pair the survivor
    // with an unrelated session that happens to occupy the old list slot.
    try term.activate(a, cwd, .{ .open = .cmd });
    try term.activate(a, cwd, .{ .close = 1 });
    term.sessions.list.items[0].unread = true;
    term.restoreView(split);
    const restored = term.captureView(true);
    if (restored.selection.active != 1 or restored.selection.partner != null) return error.LostPartner;
    if (term.sessions.current().?.unread) return error.StaleUnread;

    try term.activate(a, cwd, .split);
    try term.activate(a, cwd, .{ .choose = 1 });
    const pair = term.captureView(true);
    if (pair.selection.active != 3 or pair.selection.partner != 1 or !pair.selection.lower) return error.BadPair;
    try term.activate(a, cwd, .{ .close = 0 });
    if (term.sessions.current().?.number != 3 or term.sessions.partner != null or term.sessions.lower) return error.BadSurvivor;
    try term.activate(a, cwd, .close_active);
    term.restoreView(pair);
    if (term.hasSession() or term.hasFocus() or term.sessions.partner != null) return error.StaleTerminalFocus;
    std.debug.print("Standalone terminal, split, resize, restart and view restoration OK\n", .{});
}
