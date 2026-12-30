//! Map terminal actions to the workbench's dock, commands and workspace.
const translate = @import("../strings.zig").tr;
const ui = @import("interface.zig");
const App = @import("app.zig");
const Component = @import("zide_ui").Terminal;
const Connection = @import("../remote/ssh.zig").Connection;
const std = @import("std");

pub fn map(action: Component.Action) ui.Action {
    return switch (action) {
        .open => |shell| .cmd(if (shell == .cmd) .new_cmd else .new_terminal),
        .close_active => .cmd(.close_terminal),
        .split => .cmd(.split_terminal),
        else => .{ .terminal = action },
    };
}

pub fn confirmPaste(ctx: *anyopaque) anyerror!bool {
    const app: *App = @ptrCast(@alignCast(ctx));
    return @import("confirmation.zig").confirm(app, .{
        .title = "粘贴多行内容到终端？",
        .detail = translate(.line_breaks_in_the_clipboard_may_run_commands),
        .accept = "继续粘贴",
        .danger = true,
    });
}

pub fn hasFocus(app: *App) bool {
    return app.layer.terminal.hasFocus() and app.owns(.terminal) and app.layer.frame.dock.isActive(.terminal);
}

pub fn activate(app: *App, action: Component.Action) !void {
    const layer = app.layer;
    if (layer.ws.remote()) |remote| {
        const c = remote.connection;
        if ((action == .open and action.open != .cmd) or (action == .split and !layer.terminal.hasSession())) {
            try connect(app, c);
            if (action == .open) return;
        }
        try layer.terminal.activate(app.allocator, c.tools.cwd, action);
        if (action == .split or action == .open) app.selectItem(.terminal);
        return;
    }
    const root = switch (action) {
        .open, .split => layer.workingDirectory(),
        else => "",
    };
    try layer.terminal.activate(app.allocator, root, action);
    if (action == .open or action == .split) app.selectItem(.terminal);
}

pub fn connect(app: *App, c: Connection) !void {
    var arena = std.heap.ArenaAllocator.init(app.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const title = try std.fmt.allocPrint(a, "{s} · {s}", .{ c.profile.transport(), c.profile.name });
    try app.layer.terminal.activate(app.allocator, c.tools.cwd, .{ .open = .{ .external = .{
        .title = title,
        .location = c.profile.workspace orelse c.profile.host,
        .argv = try c.argv(a, .terminal),
    } } });
    app.selectItem(.terminal);
    app.desk.invalidate();
}

pub fn execute(app: *App, cmd: ui.Command) !void {
    const terminal = &app.layer.terminal;
    switch (cmd) {
        .new_terminal, .new_cmd => try activate(app, .{ .open = if (cmd == .new_cmd) .cmd else .powershell }),
        .terminal => {
            if (hasFocus(app)) {
                terminal.setFocus(false);
                app.toggleDrawer(.terminal);
            } else app.selectItem(.terminal);
        },
        .split_terminal => try activate(app, .split),
        .close_terminal => try activate(app, .close_active),
        .next_terminal, .prev_terminal => {
            terminal.step(cmd == .prev_terminal);
            app.selectItem(.terminal);
        },
        else => unreachable,
    }
    app.desk.invalidate();
}
