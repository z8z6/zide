//! Owns live shells. Views refer to stable session numbers across list edits.
const std = @import("std");
const Pty = @import("pty.zig");
const Screen = @import("screen.zig");
const Allocator = std.mem.Allocator;
pub const Shell = Pty.Shell;
const Sessions = @This();

pub const Selection = struct {
    anchor: usize = 0,
    end: usize = 0,
    pub fn lo(self: Selection) usize {
        return @min(self.anchor, self.end);
    }
    pub fn hi(self: Selection) usize {
        return @max(self.anchor, self.end);
    }
    pub fn active(self: Selection) bool {
        return self.anchor != self.end;
    }
};

pub const Session = struct {
    number: usize,
    launch: std.heap.ArenaAllocator.State,
    shell: Shell,
    cwd: []const u8,
    pty: *Pty,
    screen: Screen,
    selection: Selection = .{},
    exit_code: ?u32 = null,
    unread: bool = false,
    pub fn deinit(self: *Session, a: Allocator) void {
        self.pty.destroy(a);
        self.screen.deinit();
        self.launch.promote(a).deinit();
        a.destroy(self);
    }
    pub fn send(self: *Session, bytes: []const u8) !void {
        if (self.exit_code != null) return;
        try self.pty.send(bytes);
        self.selection = .{};
        self.screen.grid.scroll = 0;
    }
    pub fn paste(self: *Session, a: Allocator, utf8: []const u8) !void {
        if (utf8.len > 128 * 1024) return error.TerminalInputFull;
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(a);
        if (self.screen.bracketed) try bytes.appendSlice(a, "\x1b[200~");
        for (utf8, 0..) |ch, i| {
            if (ch == '\n' and i > 0 and utf8[i - 1] == '\r') continue;
            if (ch < 0x20 and ch != '\r' and ch != '\t' and ch != '\n') continue;
            try bytes.append(a, if (ch == '\n') '\r' else ch);
        }
        if (self.screen.bracketed) try bytes.appendSlice(a, "\x1b[201~");
        try self.send(bytes.items);
    }
    pub fn poll(self: *Session) !bool {
        var buf: [16384]u8 = undefined;
        var changed = false;
        // Limit each turn so a noisy background terminal cannot monopolize input.
        for (0..4) |_| {
            const n = self.pty.receive(&buf);
            if (n == 0) break;
            changed = true;
            try self.screen.feed(buf[0..n]);
            if (self.screen.reply_len > 0) {
                const size = self.screen.reply_len;
                self.screen.reply_len = 0;
                self.pty.send(self.screen.reply[0..size]) catch {};
            }
        }
        if (self.exit_code == null) {
            self.exit_code = self.pty.exitCode();
            if (self.exit_code != null) changed = true;
        }
        return changed;
    }
    pub fn resize(self: *Session, cols: usize, rows: usize) !void {
        if (self.screen.grid.cols == cols and self.screen.grid.rows == rows) return;
        try self.screen.resize(cols, rows);
        self.selection = .{};
        if (self.exit_code == null) self.pty.resize(cols, rows) catch |err| {
            self.exit_code = self.pty.exitCode();
            if (self.exit_code == null) return err;
        };
    }
    pub fn scroll(self: *Session, amount: isize) void {
        const g = &self.screen.grid;
        const n: usize = @abs(amount);
        g.scroll = if (amount > 0) @min(g.history, g.scroll + n) else g.scroll -| n;
        self.selection = .{};
    }
};

list: std.ArrayList(*Session) = .empty,
sequence: usize = 0,
active: usize = 0,
partner: ?usize = null,
lower: bool = false,
focused: bool = false,
first: usize = 0,
reveal: bool = false,

pub fn current(self: *const Sessions) ?*Session {
    return if (self.list.items.len > 0) self.list.items[self.active] else null;
}
pub fn deinit(self: *Sessions, a: Allocator) void {
    for (self.list.items) |s| s.deinit(a);
    self.list.deinit(a);
}
fn createSession(a: Allocator, shell: Shell, cwd: []const u8, number: usize) !*Session {
    const item = try a.create(Session);
    errdefer a.destroy(item);
    // External argv may come from a short-lived command or a closing session.
    var launch = std.heap.ArenaAllocator.init(a);
    errdefer launch.deinit();
    const spec = try shell.copy(launch.allocator());
    const dir = try launch.allocator().dupe(u8, cwd);
    var screen = try Screen.init(a, 96, 12);
    errdefer screen.deinit();
    const pty = try Pty.start(a, spec, dir, 96, 12);
    item.* = .{ .number = number, .launch = launch.state, .shell = spec, .cwd = dir, .pty = pty, .screen = screen };
    return item;
}

/// Only replace the process after launch succeeds. The list position,
/// session number and any split in this or another view stay valid.
pub fn restart(self: *Sessions, a: Allocator) !void {
    const old = self.current() orelse return;
    if (old.exit_code == null) return;
    self.list.items[self.active] = try createSession(a, old.shell, old.cwd, old.number);
    old.deinit(a);
    self.reveal = true;
}

pub fn start(self: *Sessions, a: Allocator, shell: Shell, cwd: []const u8, split: bool) !void {
    try self.list.ensureUnusedCapacity(a, 1);
    const item = try createSession(a, shell, cwd, self.sequence + 1);
    self.sequence = item.number;
    self.partner = if (split and self.current() != null) self.active else null;
    self.lower = self.partner != null;
    self.active = self.list.items.len;
    self.list.appendAssumeCapacity(item);
    self.focused = true;
    self.reveal = true;
}
pub fn choose(self: *Sessions, id: usize) void {
    if (id >= self.list.items.len) return;
    if (self.partner == id) {
        self.partner = self.active;
        self.lower = !self.lower;
    }
    self.active = id;
    self.list.items[id].unread = false;
    self.focused = true;
    self.reveal = true;
}
pub fn toggleSplit(self: *Sessions, a: Allocator, cwd: []const u8) !void {
    if (self.partner != null) {
        self.partner = null;
        self.lower = false;
        return;
    }
    if (self.list.items.len >= 2) {
        self.partner = (self.active + 1) % self.list.items.len;
        self.lower = false;
        self.list.items[self.partner.?].unread = false;
        return;
    }
    if (self.current() == null) try self.start(a, .powershell, cwd, false);
    const current_session = self.current().?;
    try self.start(a, current_session.shell, if (current_session.shell == .external) current_session.cwd else cwd, true);
}

pub const View = struct {
    active: ?usize = null,
    partner: ?usize = null,
    lower: bool = false,
};

pub fn capture(self: *const Sessions) View {
    return .{
        .active = if (self.current()) |s| s.number else null,
        .partner = if (self.partner) |i| self.list.items[i].number else null,
        .lower = self.lower,
    };
}

fn indexOf(self: *const Sessions, number: ?usize) ?usize {
    const wanted = number orelse return null;
    for (self.list.items, 0..) |s, i| if (s.number == wanted) return i;
    return null;
}

pub fn restore(self: *Sessions, view: View) void {
    const active = self.indexOf(view.active);
    const other = self.indexOf(view.partner);
    // If a shared shell closed elsewhere, keep its surviving partner alone.
    const fallback = @min(self.active, self.list.items.len -| 1);
    self.active = active orelse other orelse fallback;
    self.partner = if (other != self.active) other else null;
    self.lower = self.partner != null and view.lower;
    if (self.current()) |session| session.unread = false;
    if (self.partner) |i| self.list.items[i].unread = false;
    self.reveal = true;
}

pub fn step(self: *Sessions, back: bool) void {
    const n = self.list.items.len;
    if (n > 0) self.choose((self.active + if (back) n - 1 else 1) % n);
}
pub fn close(self: *Sessions, a: Allocator, id: usize) void {
    if (id >= self.list.items.len) return;
    // Resolve both panes by session number, just like a view switch.
    // Only a single pane with no survivor needs the adjacent list slot.
    const previous = self.capture();
    const closing_active = id == self.active;
    const item = self.list.orderedRemove(id);
    item.deinit(a);
    self.restore(previous);
    self.focused = self.current() != null and (self.focused or closing_active);
}
pub fn poll(self: *Sessions) !bool {
    var changed = false;
    for (self.list.items, 0..) |s, i| {
        if (try s.poll()) {
            changed = true;
            if (i != self.active and self.partner != i) s.unread = true;
        }
    }
    return changed;
}
